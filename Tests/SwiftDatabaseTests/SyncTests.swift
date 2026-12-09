import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose tokens count pages: token `n` covers the first `n` pages.
private final class PagedServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Identifier = Database<PagedServer>.Snapshot.ID
    typealias Token = Int
    typealias Snapshot = Database<PagedServer>.Snapshot
    struct Failure: Error, Codable, Hashable {}

    let pages: [[Snapshot]]
    /// Identifiers each page removes, by page index.
    let removals: [Int: [Identifier]]
    /// The page that throws instead of being saved, counted from 1.
    let failingPage: Int?
    /// A zone removed by the next fetch, if any.
    let removedZone = Mutex<String??>(nil)
    /// Each fetch's token, in order.
    let tokens = Mutex<[Int?]>([])

    init(_ pages: [[Snapshot]], removals: [Int: [Identifier]] = [:], failingPage: Int? = nil) {
        self.pages = pages
        self.removals = removals
        self.failingPage = failingPage
    }

    func fetchChanges(into session: Database<PagedServer>.Session) async throws {
        let token = try session.token()
        tokens.withLock { $0.append(token) }
        if let zone = removedZone.withLock({ $0 }) { try session.transaction { $0.delete(zone: zone) } }
        for number in (token ?? 0)..<pages.count {
            if number + 1 == failingPage { throw Failure() }
            let page = pages[number]
            let removed = removals[number] ?? []
            try session.transaction { batch in
                for row in page { batch.merge(snapshot: row) }
                for id in removed { batch.delete(id: id) }
                batch.save(token: number + 1)
            }
        }
        // Caught up: an empty page still saves the latest token.
        try session.transaction { $0.save(token: pages.count) }
    }

    func sendChanges(from session: Database<PagedServer>.Session) async throws {}
}

/// A server whose account the test sets, which fails to answer when `failing` is set.
///
/// It keeps the account last synced as a token, and deletes everything when the account changes, so the first
/// account keeps what was saved while signed out.
private final class AccountServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Token = String
    struct Failure: Error, Codable, Hashable {}

    let current = Mutex<String?>(nil)
    let failing = Mutex(false)
    let fetches = Mutex(0)

    func fetchChanges(into session: Database<AccountServer>.Session) async throws {
        if failing.withLock({ $0 }) { throw Failure() }
        let account = current.withLock { $0 }
        let synced = try session.token(for: "account")
        if account != synced {
            try session.transaction { batch in
                if synced != nil { batch.deleteAll() }
                batch.save(token: account, for: "account")
            }
        }
        fetches.withLock { $0 += 1 }
    }

    func sendChanges(from session: Database<AccountServer>.Session) async throws {}
}

/// A server that sends each `Bookmark` with the title of the `Note` with the same id, read while sending.
private final class RelationServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Identifier = Database<RelationServer>.Snapshot.ID
    typealias Token = Int
    typealias Snapshot = Database<RelationServer>.Snapshot

    /// What the server keeps for one row.
    struct Record: Sendable {
        var row: Snapshot
        var related: String?
    }

    let sent = Mutex<[Record]>([])

    func fetchChanges(into session: Database<RelationServer>.Session) async throws {}

    func sendChanges(from session: Database<RelationServer>.Session) async throws {
        let records = try session.pending().map { row in
            guard row.id.type == "Bookmark" else { return Record(row: row) }
            let note = try session.fetch(id: Identifier(type: "Note", id: row.id.id, zone: row.id.zone))?.json
                .flatMap { try? JSONDecoder().decode(Note.self, from: $0) }
            return Record(row: row, related: note?.title)
        }
        sent.withLock { $0 += records }
        try session.transaction { batch in
            for record in records { batch.rebase(snapshot: record.row) }
        }
    }
}

/// A value that points at the `Note` with the same id.
private struct Bookmark: Codable, Identifiable {
    var id: String
}

private func note(_ key: String) -> PagedServer.Snapshot {
    serverRow(key, json: Data(#"{"id":"\#(key)","title":"A"}"#.utf8), tag: nil)
}

struct SyncTests {
    let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database.sqlite")

    // MARK: Pages and tokens

    @Test func savesEveryPageAndItsToken() async throws {
        let server = PagedServer([[note("1")], [note("2"), note("3")]])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        #expect(try database.text(#"SELECT id ->> '$.id' FROM "values" ORDER BY 1"#).map { $0[0] } == ["1", "2", "3"])
        #expect(try database.token() == 2)
        #expect(server.tokens.withLock { $0 } == [nil])
    }

    @Test func fetchesSinceTheSavedToken() async throws {
        let server = PagedServer([[note("1")]])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        try await database.sync()
        #expect(server.tokens.withLock { $0 } == [nil, 1])
    }

    @Test func keepsTheTokenAcrossRelaunch() async throws {
        let server = PagedServer([[note("1")]])
        try await Database(for: [], server: server, file: file).sync()
        try await Database(for: [], server: server, file: file).sync()
        #expect(server.tokens.withLock { $0 } == [nil, 1])
    }

    @Test func emptyPagesStillMoveTheTokenForward() async throws {
        let server = PagedServer([[], []])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        #expect(try database.token() == 2)
        #expect(try database.ids().isEmpty)
    }

    @Test func aFailedFetchKeepsEveryPageSavedBeforeIt() async throws {
        let server = PagedServer([[note("1")], [note("2")], [note("3")]], failingPage: 3)
        let database = try Database(for: [], server: server, file: nil)
        let error = await #expect(throws: DatabaseError.self) { try await database.sync() }
        #expect(error?.serverError is PagedServer.Failure, "The server's own error, kept as it threw it.")
        #expect(try database.token() == 2)
        #expect(try database.ids().count == 2)
    }

    @Test func anUnreadableTokenFetchesEverything() async throws {
        let server = PagedServer([[note("1")]])
        let database = try Database(for: [], server: server, file: nil)
        try database.execute(#"INSERT INTO sync (name, value) VALUES ('', '"not a number"')"#)
        try await database.sync()
        #expect(server.tokens.withLock { $0 } == [nil])
    }

    @Test func deletingAllForgetsTheToken() async throws {
        let server = PagedServer([[note("1")]])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        try Database<PagedServer>.Session(database: database).transaction { $0.deleteAll() }
        #expect(try database.token() == nil)
        #expect(try database.ids().isEmpty)
    }

    @Test func aPageRemovesTheIdentifiersItNames() async throws {
        let server = PagedServer([[note("1"), note("2")], []], removals: [1: [PagedServer.Snapshot.ID(type: "Note", id: "1", zone: nil)]])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        #expect(try database.text(#"SELECT id ->> '$.id' FROM "values""#).map { $0[0] } == ["2"])
    }

    @Test func aZoneRemovedOnTheServerIsRemovedHere() async throws {
        let server = PagedServer([])
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A"), in: "work") }
        try database.transaction { $0.insert(Note(id: "1", title: "A"), in: "home") }
        server.removedZone.withLock { $0 = .some("work") }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "1", in: "home") != nil)
    }

    // MARK: Accounts

    @Test func theFirstAccountKeepsValuesSavedBeforeIt() async throws {
        let server = AccountServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        server.current.withLock { $0 = "alice" }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1") != nil)
    }

    @Test func theSameAccountKeepsEverything() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1") != nil)
    }

    @Test func switchingAccountsRemovesEverything() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        server.current.withLock { $0 = "bob" }
        try await database.sync()
        #expect(try database.ids().isEmpty)
    }

    @Test func signingOutRemovesEverythingAndTheNextAccountStartsClean() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        server.current.withLock { $0 = nil }
        try await database.sync()
        #expect(try database.ids().isEmpty)
        try database.transaction { $0.insert(Note(id: "2", title: "B")) }
        server.current.withLock { $0 = "bob" }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "2") != nil)
    }

    @Test func theAccountSurvivesRelaunch() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        try await Database(for: [Note.self], server: server, file: file).sync()
        try Database(for: [Note.self], server: server, file: file).transaction { $0.insert(Note(id: "1", title: "A")) }
        server.current.withLock { $0 = "bob" }
        let database = try Database(for: [Note.self], server: server, file: file)
        try await database.sync()
        #expect(try database.ids().isEmpty)
    }

    @Test func anAccountThatFailsStopsTheSyncAndKeepsEverything() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        server.failing.withLock { $0 = true }
        let error = await #expect(throws: DatabaseError.self) { try await database.sync() }
        #expect(error?.serverError is AccountServer.Failure, "The server's own error, kept as it threw it.")
        #expect(server.fetches.withLock { $0 } == 1)
        #expect(try database.fetch(Note.self, id: "1") != nil)
    }

    // MARK: Sending

    @Test func aServerReadsOtherStoredValuesWhileSending() async throws {
        let server = RelationServer()
        let database = try Database(for: [Note.self, Bookmark.self], server: server, file: nil)
        try database.transaction { $0.insert(Note(id: "groceries", title: "Milk and eggs"), in: "home") }
        try database.transaction { $0.insert(Bookmark(id: "groceries"), in: "home") }
        try await database.sync()
        let bookmark = try #require(server.sent.withLock { $0 }.first { $0.row.id.type == "Bookmark" })
        #expect(bookmark.related == "Milk and eggs")
        #expect(try database.pending().isEmpty)
    }
}
