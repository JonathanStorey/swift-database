import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose tokens count pages: token `n` covers the first `n` pages of a store.
private final class PagedServer: SyncableServer {
    struct Failure: Error {}

    let pages: [Database.Storage: [[Database.Change]]]
    /// The page that throws instead of being handed over, counted from 1.
    let failingPage: Int?
    /// Each fetch's store and token, in order.
    let fetches = Mutex<[(storage: Database.Storage, token: Int?)]>([])

    init(_ pages: [Database.Storage: [[Database.Change]]], failingPage: Int? = nil) {
        self.pages = pages
        self.failingPage = failingPage
    }

    func fetch(since token: Int?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Int) throws -> Void) async throws {
        guard let storage else { return }
        fetches.withLock { $0.append((storage, token)) }
        let pages = pages[storage] ?? []
        for number in (token ?? 0)..<pages.count {
            if number + 1 == failingPage { throw Failure() }
            try batch(pages[number], number + 1)
        }
        // Caught up: an empty page still hands over the latest token.
        try batch([], pages.count)
    }

    func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {}

    func tokens(in storage: Database.Storage) -> [Int?] {
        fetches.withLock { $0.filter { $0.storage == storage }.map(\.token) }
    }
}

/// A server whose token is text, to stand in for a token from another server type.
private struct TextServer: SyncableServer {
    func fetch(since token: String?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], String) throws -> Void) async throws {}
    func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {}
}

private func note(_ key: String, in storage: Database.Storage) -> Database.Change {
    .insert(type: "Note", key: key, store: storage, json: Data(#"{"id":"\#(key)"}"#.utf8), tag: nil)
}

private extension Database {
    func keys(in storage: Database.Storage) throws -> [String?] {
        try execute(#"SELECT key FROM "values" ORDER BY key"#, in: storage).map { $0[0] }
    }
}

struct SyncTests {
    let url = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database")

    @Test func savesEveryPageAndItsToken() async throws {
        let server = PagedServer(["zone": [[note("1", in: "zone")], [note("2", in: "zone"), note("3", in: "zone")]]])
        let database = try Database(root: nil, server: server)
        try await database.sync(in: "zone")
        #expect(try database.keys(in: "zone") == ["1", "2", "3"])
        #expect(try database.token(Int.self, in: "zone") == 2)
        #expect(server.tokens(in: "zone") == [nil])
    }

    @Test func fetchesSinceTheSavedToken() async throws {
        let server = PagedServer(["zone": [[note("1", in: "zone")]]])
        let database = try Database(root: nil, server: server)
        try await database.sync(in: "zone")
        try await database.sync(in: "zone")
        #expect(server.tokens(in: "zone") == [nil, 1])
    }

    @Test func keepsTheTokenAcrossRelaunch() async throws {
        let server = PagedServer(["zone": [[note("1", in: "zone")]]])
        try await Database(root: url, server: server).sync(in: "zone")
        try await Database(root: url, server: server).sync(in: "zone")
        #expect(server.tokens(in: "zone") == [nil, 1])
    }

    @Test func emptyPagesStillMoveTheTokenForward() async throws {
        let server = PagedServer(["zone": [[], []]])
        let database = try Database(root: nil, server: server)
        try await database.sync(in: "zone")
        #expect(try database.token(Int.self, in: "zone") == 2)
        #expect(try database.keys(in: "zone").isEmpty)
    }

    @Test func aFailedFetchKeepsEveryPageSavedBeforeIt() async throws {
        let pages: [Database.Storage: [[Database.Change]]] = ["zone": [[note("1", in: "zone")], [note("2", in: "zone")]]]
        let database = try Database(root: url, server: PagedServer(pages, failingPage: 2))
        await #expect(throws: PagedServer.Failure.self) { try await database.sync(in: "zone") }
        #expect(try database.keys(in: "zone") == ["1"])
        #expect(try database.token(Int.self, in: "zone") == 1)

        let server = PagedServer(pages)
        let reopened = try Database(root: url, server: server)
        try await reopened.sync(in: "zone")
        #expect(server.tokens(in: "zone") == [1])
        #expect(try reopened.keys(in: "zone") == ["1", "2"])
    }

    @Test func syncsEveryStoreWithItsOwnToken() async throws {
        let server = PagedServer([
            .default: [[note("a", in: .default)]],
            "zone": [[note("1", in: "zone")], [note("2", in: "zone")]],
        ])
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "local"), store: "zone")])
        try await database.sync()
        #expect(try database.token(Int.self, in: .default) == 1)
        #expect(try database.token(Int.self, in: "zone") == 2)
        try await database.sync()
        #expect(server.tokens(in: .default) == [nil, 1])
        #expect(server.tokens(in: "zone") == [nil, 2])
    }

    @Test func neverFetchesInMemory() async throws {
        let server = PagedServer([.inMemory: [[note("1", in: .inMemory)]]])
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "local"), store: .inMemory)])
        try await database.sync()
        try await database.sync(in: .inMemory)
        #expect(server.tokens(in: .inMemory).isEmpty)
    }

    @Test func doesNothingWithoutAServer() async throws {
        let database = try Database(root: nil)
        try await database.sync()
        #expect(try database.token(Int.self, in: .default) == nil)
    }

    @Test func anUnreadableTokenFetchesEverything() async throws {
        try Database(root: url).save(server: [], token: "cursor", in: "zone")
        let server = PagedServer(["zone": [[note("1", in: "zone")]]])
        let database = try Database(root: url, server: server)
        #expect(try database.token(Int.self, in: "zone") == nil)
        try await database.sync(in: "zone")
        #expect(server.tokens(in: "zone") == [nil])
        #expect(try database.token(Int.self, in: "zone") == 1)
        #expect(try database.token(String.self, in: "zone") == nil)
    }

    @Test func savesTheTokenWithItsStoresChanges() throws {
        let database = try Database(root: nil, server: TextServer())
        try database.save(server: [note("1", in: "zone")], token: "next", in: "zone")
        #expect(try database.token(String.self, in: "zone") == "next")
        #expect(try database.token(String.self, in: .default) == nil)
    }

    @Test func removingAllForgetsTheToken() async throws {
        let server = PagedServer(["zone": [[note("1", in: "zone")]]])
        let database = try Database(root: url, server: server)
        try await database.sync(in: "zone")
        try database.removeAll(keepingValues: true)
        #expect(try database.token(Int.self, in: "zone") == nil)
        #expect(try database.keys(in: "zone") == ["1"])
        try await database.sync(in: "zone")
        try database.removeAll(keepingValues: false)
        #expect(try database.token(Int.self, in: "zone") == nil)
        #expect(server.tokens(in: "zone") == [nil, nil])
    }
}

private struct Note: Codable, Identifiable {
    var id: String
}
