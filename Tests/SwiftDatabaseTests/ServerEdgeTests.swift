import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose `fetch` and `send` run the closures each test gives it.
private final class ScriptedServer<Token: Codable & Sendable>: SyncableServer {
    typealias Fetch = @Sendable (Token?, Database.Storage, @Sendable ([Database.Change], Token) throws -> Void) async throws -> Void
    typealias Send = @Sendable ([Database.Change], Database.Storage, @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws -> Void

    let onFetch: Fetch
    let onSend: Send
    /// Each token `fetch` received, in order.
    let tokens = Mutex<[Token?]>([])
    /// Each list of type names `fetch` received, in order.
    let types = Mutex<[[String]]>([])
    /// Each array of changes `send` received, in order.
    let sends = Mutex<[[Database.Change]]>([])

    init(fetch: @escaping Fetch = { _, _, _ in }, send: @escaping Send = { _, _, _ in }) {
        onFetch = fetch
        onSend = send
    }

    func fetch(_ types: [String], since token: Token?, in storage: Database.Storage, batch: @Sendable ([Database.Change], Token) throws -> Void) async throws {
        tokens.withLock { $0.append(token) }
        self.types.withLock { $0.append(types) }
        try await onFetch(token, storage, batch)
    }

    func send(_ changes: [Database.Change], in storage: Database.Storage, batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        sends.withLock { $0.append(changes) }
        try await onSend(changes, storage, batch)
    }
}

private struct Failure: Error {}

/// Counts calls from inside a server's closures.
private final class Counter: Sendable {
    let count = Mutex(0)

    /// Adds one and returns the new count.
    func next() -> Int { count.withLock { $0 += 1; return $0 } }
}

private struct Cursor: Codable, Equatable, Sendable {
    var page: Int
    var marker: Data
}

private struct Zebra: Codable { var id: String }
private struct Apple: Codable { var id: String }

private struct Note: Codable, Identifiable {
    var id: String
    var title: String
}

private func note(_ key: String, title: String = "A", store: Database.Storage = .default) -> Database.Change {
    .insert(type: "Note", key: key, store: store, json: Data(#"{"id":"\#(key)","title":"\#(title)"}"#.utf8), tag: Data([1]))
}

/// Accepts every change with tag `9`.
private func acceptAll(_ changes: [Database.Change], _ batch: ([Database.Row.ID: Data?]) throws -> Void) throws {
    try batch(Dictionary(changes.map { ($0.row.id, Data([9])) }, uniquingKeysWith: { $1 }))
}

private extension Database {
    func keys(in storage: Database.Storage = .default) throws -> [String?] {
        try execute(#"SELECT key FROM "values" ORDER BY key"#, in: storage).map { $0[0] }
    }

    func value(_ key: String, in storage: Database.Storage = .default) throws -> JSONRepresentation? {
        try execute(#"SELECT value FROM "values" WHERE key = ?"#, [key], in: storage).first?[0].flatMap(JSONRepresentation.init(text:))
    }

    func pendingKeys(in storage: Database.Storage = .default) throws -> [String] {
        try pending(in: storage).map(\.row.id.key)
    }
}

/// Every edge of the `fetch` and `send` contract, with servers scripted per test.
struct ServerEdgeTests {
    let url = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database")

    // MARK: Fetch: tokens

    @Test func aStructTokenComesBackExactly() async throws {
        let cursor = Cursor(page: 3, marker: Data([0, 255, 10]))
        let server = ScriptedServer<Cursor>(fetch: { _, _, batch in try batch([], cursor) })
        let database = try Database(root: url, server: server)
        try await database.sync()
        try await Database(root: url, server: server).sync()
        #expect(server.tokens.withLock { $0 } == [nil, cursor])
    }

    @Test func aDateTokenComesBackExactly() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 812_345_678.25)
        let server = ScriptedServer<Date>(fetch: { _, _, batch in try batch([], date) })
        let database = try Database(root: nil, server: server)
        try await database.sync()
        try await database.sync()
        #expect(server.tokens.withLock { $0 } == [nil, date])
    }

    @Test func theLastTokenOfAFetchWins() async throws {
        let server = ScriptedServer<Int>(fetch: { _, _, batch in
            try batch([], 1)
            try batch([], 5)
            try batch([], 3)
        })
        let database = try Database(root: nil, server: server)
        try await database.sync()
        #expect(try database.token(Int.self, in: .default) == 3)
    }

    @Test func aFetchThatHandsOverNothingKeepsTheOldToken() async throws {
        let server = ScriptedServer<Int>(fetch: { token, _, batch in
            if token == nil { try batch([], 4) }
        })
        let database = try Database(root: nil, server: server)
        try await database.sync()
        try await database.sync()
        try await database.sync()
        #expect(server.tokens.withLock { $0 } == [nil, 4, 4])
    }

    @Test func aFetchThatHandsOverNothingCreatesNoStoreFile() async throws {
        let database = try Database(root: url, server: ScriptedServer<Int>())
        try await database.sync(in: "new")
        let path = try #require(database.url(for: "new")).path(percentEncoded: false)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func anEmptyPageCreatesTheStoreForItsToken() async throws {
        let database = try Database(root: url, server: ScriptedServer<Int>(fetch: { _, _, batch in try batch([], 1) }))
        try await database.sync(in: "new")
        #expect(try database.token(Int.self, in: "new") == 1)
    }

    @Test func eachStoreGetsItsOwnTokenAndItsOwnStoreName() async throws {
        let server = ScriptedServer<String>(fetch: { _, storage, batch in try batch([], storage.logText) })
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "a"), .insert(Note(id: "1", title: "B"), store: "b")])
        try await database.sync()
        #expect(try database.token(String.self, in: .default) == "default")
        #expect(try database.token(String.self, in: "a") == #""a""#)
        #expect(try database.token(String.self, in: "b") == #""b""#)
    }

    @Test func removingOneStoreForgetsOnlyItsToken() async throws {
        let server = ScriptedServer<Int>(fetch: { _, _, batch in try batch([], 7) })
        let database = try Database(root: url, server: server)
        try await database.sync(in: "a")
        try await database.sync(in: "b")
        try database.removeAll(keepingValues: false, in: "a")
        #expect(try database.token(Int.self, in: "a") == nil)
        #expect(try database.token(Int.self, in: "b") == 7)
    }

    @Test func fetchNamesEveryRegisteredTypeSorted() async throws {
        let server = ScriptedServer<Int>()
        try await Database(for: [Zebra.self, Apple.self], root: nil, server: server).sync()
        #expect(server.types.withLock { $0 } == [["Apple", "Zebra"]])
    }

    @Test func fetchNamesNoTypesWhenNoneAreRegistered() async throws {
        let server = ScriptedServer<Int>()
        try await Database(root: nil, server: server).sync()
        #expect(server.types.withLock { $0 } == [[]])
    }

    // MARK: Fetch: pages

    @Test func pagesMergeWithLocalEdits() async throws {
        let server = ScriptedServer<Int>(fetch: { _, _, batch in
            try batch([.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"Server","body":"x"}"#.utf8), tag: Data([2]))], 1)
        })
        let database = try Database(root: nil, server: server)
        try database.save(server: [.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"Old","body":"x"}"#.utf8), tag: Data([1]))])
        try database.save([.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"Old","body":"Local"}"#.utf8), tag: nil)])
        try await database.sync()
        #expect(try database.value("1") == JSONRepresentation(text: #"{"id":"1","title":"Server","body":"Local"}"#))
        // The merged value is what goes up, with the server's latest tag.
        let sent = try #require(server.sends.withLock { $0 }.first?.first)
        #expect(sent.row.tag == Data([2]))
    }

    @Test func aPageCanInsertAndRemoveTogether() async throws {
        let server = ScriptedServer<Int>(fetch: { _, _, batch in
            try batch([note("1"), note("2"), .remove(type: "Note", key: "1", store: .default)], 1)
        })
        let database = try Database(root: nil, server: server)
        try await database.sync()
        #expect(try database.keys() == ["2"])
    }

    @Test func aBadBodyInAPageKeepsItsTagAndTheRestOfThePage() async throws {
        let server = ScriptedServer<Int>(fetch: { _, _, batch in
            try batch([.insert(type: "Note", key: "1", store: .default, json: Data("not json".utf8), tag: Data([5])), note("2")], 1)
        })
        let database = try Database(root: nil, server: server)
        try await database.sync()
        #expect(try database.execute(#"SELECT key, hex(tag), value IS NULL FROM "values" ORDER BY key"#)
            == [["1", "05", "1"], ["2", "01", "0"]])
        #expect(try database.value("2") == JSONRepresentation(text: #"{"id":"2","title":"A"}"#))
        #expect(try database.token(Int.self, in: .default) == 1)
    }

    @Test func aPageNamingAnotherStoreSavesThereButTheTokenStaysWithTheFetchedStore() async throws {
        let server = ScriptedServer<Int>(fetch: { _, storage, batch in
            guard storage == "a" else { return }
            try batch([note("1", store: "b")], 1)
        })
        let database = try Database(root: url, server: server)
        try await database.sync(in: "a")
        #expect(try database.keys(in: "b") == ["1"])
        #expect(try database.token(Int.self, in: "a") == 1)
        #expect(try database.token(Int.self, in: "b") == nil)
    }

    @Test func aFetchThatFailsSendsNothing() async throws {
        let server = ScriptedServer<Int>(fetch: { _, _, _ in throw Failure() })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(server.sends.withLock { $0 }.isEmpty)
        #expect(try database.pendingKeys() == ["1"])
    }

    @Test func aFailingStoreStillThrowsWhenOthersSucceed() async throws {
        let server = ScriptedServer<Int>(fetch: { _, storage, batch in
            if storage == "bad" { throw Failure() }
            try batch([], 1)
        })
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "bad")])
        await #expect(throws: Failure.self) { try await database.sync() }
    }

    // MARK: Send: what is sent

    @Test func onlyPendingChangesAreSent() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in try acceptAll(changes, batch) })
        let database = try Database(root: nil, server: server)
        try database.save(server: [note("synced")])
        try database.save([.insert(Note(id: "new", title: "A"))])
        try await database.sync()
        #expect(server.sends.withLock { $0 }.map { $0.map(\.row.id.key) } == [["new"]])
    }

    @Test func eachStoreSendsOnlyItsOwnChanges() async throws {
        let server = ScriptedServer<Int>(send: { changes, storage, batch in
            #expect(changes.allSatisfy { $0.row.id.store == storage })
            try acceptAll(changes, batch)
        })
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "a"), .insert(Note(id: "2", title: "B"), store: "b"), .insert(Note(id: "3", title: "C"))])
        try await database.sync()
        #expect(server.sends.withLock { $0 }.count == 3)
        #expect(try database.pendingKeys(in: "a").isEmpty)
        #expect(try database.pendingKeys(in: "b").isEmpty)
        #expect(try database.pendingKeys().isEmpty)
    }

    @Test func pendingChangesSurviveRelaunch() async throws {
        try Database(root: url).save([.insert(Note(id: "1", title: "A"))])
        let server = ScriptedServer<Int>(send: { changes, _, batch in try acceptAll(changes, batch) })
        try await Database(root: url, server: server).sync()
        #expect(server.sends.withLock { $0 }.map { $0.map(\.row.id.key) } == [["1"]])
        #expect(try Database(root: url).pendingKeys().isEmpty)
    }

    @Test func aRemovalIsSentWithItsLastTag() async throws {
        let server = ScriptedServer<Int>()
        let database = try Database(root: nil, server: server)
        try database.save(server: [note("1")])
        try database.save([.remove(Note.self, id: "1")])
        try await database.sync()
        #expect(server.sends.withLock { $0 } == [[.remove(Database.Row(id: .init(type: "Note", key: "1"), json: nil, tag: Data([1])))]])
    }

    @Test func anUnreadableStoredValueIsSentButNeverConfirmed() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in try acceptAll(changes, batch) })
        let database = try Database(root: nil, server: server)
        try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', '1', 'oops', '[]')"#)
        try await database.sync()
        #expect(server.sends.withLock { $0 }.first?.first?.row.json == Data("oops".utf8))
        #expect(try database.pendingKeys() == ["1"])
    }

    @Test func afterForgettingTheServerEverythingIsSentAsNewWithoutTags() async throws {
        let server = ScriptedServer<Int>()
        let database = try Database(root: nil, server: server)
        try database.save(server: [note("1"), note("2")])
        try database.removeAll(keepingValues: true)
        try await database.sync()
        let sent = try #require(server.sends.withLock { $0 }.first)
        #expect(sent.map(\.row.id.key) == ["1", "2"])
        #expect(sent.allSatisfy { $0.row.tag == nil })
    }

    // MARK: Send: confirmations

    @Test func confirmationsInSeveralBatchesAreEachSaved() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in
            for change in changes { try batch([change.row.id: Data([9])]) }
        })
        let database = try Database(root: nil, server: server)
        try database.save((1...5).map { .insert(Note(id: "\($0)", title: "A")) })
        try await database.sync()
        #expect(try database.pendingKeys().isEmpty)
    }

    @Test func aFailureAfterSomeBatchesKeepsTheirConfirmations() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in
            try batch([changes[0].row.id: Data([9])])
            throw Failure()
        })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A")), .insert(Note(id: "2", title: "B"))])
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(try database.pendingKeys() == ["2"])
    }

    @Test func aFailureBeforeAnyBatchKeepsEverythingPending() async throws {
        let server = ScriptedServer<Int>(send: { _, _, _ in throw Failure() })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(try database.pendingKeys() == ["1"])
    }

    @Test func onlyAcceptedChangesAreConfirmed() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in
            try batch(Dictionary(changes.filter { $0.row.id.key != "2" }.map { ($0.row.id, Data([9])) }, uniquingKeysWith: { $1 }))
        })
        let database = try Database(root: nil, server: server)
        try database.save((1...3).map { .insert(Note(id: "\($0)", title: "A")) })
        try await database.sync()
        #expect(try database.pendingKeys() == ["2"])
    }

    @Test func aRejectedChangeIsSentAgainOnTheNextSync() async throws {
        let attempts = Counter()
        let server = ScriptedServer<Int>(send: { changes, _, batch in
            if attempts.next() > 1 { try acceptAll(changes, batch) }
        })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        #expect(try database.pendingKeys() == ["1"])
        try await database.sync()
        #expect(try database.pendingKeys().isEmpty)
        #expect(server.sends.withLock { $0 }.count == 2)
    }

    @Test func aConfirmationForSomethingNeverSentIsIgnored() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in
            try batch([Database.Row.ID(type: "Note", key: "ghost"): Data([9])])
            try acceptAll(changes, batch)
        })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        #expect(try database.keys() == ["1"])
    }

    @Test func confirmingTheSameBatchTwiceIsHarmless() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in
            try acceptAll(changes, batch)
            try acceptAll(changes, batch)
        })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A")), .remove(Note(id: "2", title: "B"))])
        try database.save(server: [note("3")])
        try database.save([.remove(Note.self, id: "3")])
        try await database.sync()
        #expect(try database.keys() == ["1"])
        #expect(try database.pendingKeys().isEmpty)
    }

    @Test func anEmptyConfirmationChangesNothing() async throws {
        let server = ScriptedServer<Int>(send: { _, _, batch in try batch([:]) })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        #expect(try database.pendingKeys() == ["1"])
    }

    @Test func aConfirmedTagIsTheOneSentNextTime() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in try acceptAll(changes, batch) })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        try database.save([.insert(Note(id: "1", title: "B"))])
        try await database.sync()
        #expect(server.sends.withLock { $0 }.last?.first?.row.tag == Data([9]))
    }
}
