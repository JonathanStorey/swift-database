import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose `fetch` and `send` run the closures each test gives it.
private final class ScriptedServer<Token: Codable & Sendable>: SyncableServer {
    typealias Fetch = @Sendable (Token?, Database.Storage, @Sendable ([Database.Change], Token) throws -> Void) async throws -> Void
    typealias FetchAll = @Sendable (Token?, @Sendable ([Database.Change], Token) throws -> Void) async throws -> Void
    typealias Send = @Sendable ([Database.Change], Database.Storage, @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws -> Void

    let onFetchAll: FetchAll
    let onFetch: Fetch
    let onSend: Send
    /// The schemas each store's fetch and each send received, in order.
    let schemas = Mutex<[[String: JSONSchema]]>([])
    /// Each call, `"all"`, a store's log text, or `"send"`, in order.
    let calls = Mutex<[String]>([])
    /// Each token the fetch of every store received, in order.
    let allTokens = Mutex<[Token?]>([])
    /// The account `account()` answers, or `nil` when signed out.
    let signedIn = Mutex<String?>(nil)
    /// Whether `account()` throws.
    let accountFails = Mutex(false)
    /// The stores `stores()` answers, or `nil` for a server without stores.
    let listed = Mutex<Set<Database.Storage>?>(nil)
    /// Whether `stores()` throws.
    let storesFail = Mutex(false)
    /// Each token `fetch` received, in order.
    let tokens = Mutex<[Token?]>([])
    /// Each array of changes `send` received, in order.
    let sends = Mutex<[[Database.Change]]>([])

    init(fetchAll: @escaping FetchAll = { _, _ in }, fetch: @escaping Fetch = { _, _, _ in }, send: @escaping Send = { _, _, _ in }) {
        onFetchAll = fetchAll
        onFetch = fetch
        onSend = send
    }

    func fetch(since token: Token?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Token) throws -> Void) async throws {
        guard let storage else {
            calls.withLock { $0.append("all") }
            allTokens.withLock { $0.append(token) }
            return try await onFetchAll(token, batch)
        }
        calls.withLock { $0.append(storage.logText) }
        tokens.withLock { $0.append(token) }
        self.schemas.withLock { $0.append(schemas) }
        try await onFetch(token, storage, batch)
    }

    func account() async throws -> String? {
        if accountFails.withLock({ $0 }) { throw Failure() }
        calls.withLock { $0.append("account") }
        return signedIn.withLock { $0 }
    }

    func stores() async throws -> Set<Database.Storage>? {
        if storesFail.withLock({ $0 }) { throw Failure() }
        guard let listed = listed.withLock({ $0 }) else { return nil }
        calls.withLock { $0.append("stores") }
        return listed
    }

    func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        calls.withLock { $0.append("send") }
        sends.withLock { $0.append(changes) }
        self.schemas.withLock { $0.append(schemas) }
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

    /// Whether `storage` has a file.
    func hasFile(_ storage: Database.Storage) throws -> Bool {
        FileManager.default.fileExists(atPath: try #require(url(for: storage)).path(percentEncoded: false))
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

    @Test func bothCallsCarryEveryRegisteredSchema() async throws {
        let server = ScriptedServer<Int>()
        let database = try Database(for: [Note.self], root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        let schemas = server.schemas.withLock { $0 }
        #expect(schemas.count == 2)
        #expect(schemas.allSatisfy { $0 == database.schemas && Array($0.keys) == ["Note"] })
    }

    // MARK: Accounts

    @Test func aServerWithoutAccountsNeverRemovesAnything() async throws {
        struct Plain: SyncableServer {
            func fetch(since token: Int?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Int) throws -> Void) async throws {}
            func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {}
        }
        #expect(try await Plain().account() == nil)
        let database = try Database(root: url, server: Plain())
        try database.save([.insert(Note(id: "1", title: "A")), .insert(Note(id: "2", title: "B"), store: "zone")])
        try await database.sync()
        try await database.sync()
        #expect(try database.keys() == ["1"])
        #expect(try database.keys(in: "zone") == ["2"])
    }

    @Test func theAccountIsAskedBeforeFetching() async throws {
        let server = ScriptedServer<Int>()
        try await Database(root: nil, server: server).sync()
        #expect(Array(server.calls.withLock { $0 }.prefix(2)) == ["account", "all"])
    }

    @Test func theFirstAccountKeepsValuesSavedBeforeIt() async throws {
        let server = ScriptedServer<Int>()
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        server.signedIn.withLock { $0 = "alice" }
        try await database.sync()
        #expect(try database.keys() == ["1"])
        #expect(try database.pendingKeys() == ["1"])
    }

    @Test func theSameAccountKeepsEverything() async throws {
        let server = ScriptedServer<Int>()
        server.signedIn.withLock { $0 = "alice" }
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        try await database.sync()
        #expect(try database.keys() == ["1"])
    }

    @Test func switchingAccountsRemovesEveryStore() async throws {
        let server = ScriptedServer<Int>(fetchAll: { _, batch in try batch([], 9) })
        server.signedIn.withLock { $0 = "alice" }
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A")), .insert(Note(id: "2", title: "B"), store: "zone")])
        try await database.sync()
        server.signedIn.withLock { $0 = "bob" }
        try await database.sync()
        #expect(try database.keys().isEmpty)
        let zone = try #require(database.url(for: "zone")).path(percentEncoded: false)
        #expect(!FileManager.default.fileExists(atPath: zone))
        // Bob's server state starts over too.
        #expect(server.allTokens.withLock { $0 } == [nil, nil])
        #expect(server.sends.withLock { $0 }.count == 2)
    }

    @Test func signingOutRemovesEveryStoreAndTheNextAccountStartsClean() async throws {
        let server = ScriptedServer<Int>()
        server.signedIn.withLock { $0 = "alice" }
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        server.signedIn.withLock { $0 = nil }
        try await database.sync()
        #expect(try database.keys().isEmpty)
        // Values saved while signed out go to the next account.
        try database.save([.insert(Note(id: "2", title: "B"))])
        server.signedIn.withLock { $0 = "bob" }
        try await database.sync()
        #expect(try database.keys() == ["2"])
    }

    @Test func theAccountSurvivesRelaunch() async throws {
        let server = ScriptedServer<Int>()
        server.signedIn.withLock { $0 = "alice" }
        let first = try Database(root: url, server: server)
        try first.save([.insert(Note(id: "1", title: "A"))])
        try await first.sync()
        try await Database(root: url, server: server).sync()
        #expect(try Database(root: url).keys() == ["1"])
        server.signedIn.withLock { $0 = "bob" }
        try await Database(root: url, server: server).sync()
        #expect(try Database(root: url).keys().isEmpty)
    }

    @Test func anAccountThatFailsStopsTheSyncAndKeepsEverything() async throws {
        let server = ScriptedServer<Int>()
        server.signedIn.withLock { $0 = "alice" }
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        server.accountFails.withLock { $0 = true }
        server.calls.withLock { $0 = [] }
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(server.calls.withLock { $0 }.isEmpty)
        #expect(try database.keys() == ["1"])
    }

    // MARK: Stores

    /// A server whose fetch hands over one value in `"zone"`, so that store has synced.
    private func zoneServer() -> ScriptedServer<Int> {
        ScriptedServer<Int>(fetch: { _, storage, batch in
            guard storage == "zone" else { return }
            try batch([note("1", store: "zone")], 1)
        })
    }

    @Test func aServerWithoutStoresNeverAddsOrRemovesOne() async throws {
        struct Plain: SyncableServer {
            func fetch(since token: Int?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Int) throws -> Void) async throws {
                guard storage == "zone" else { return }
                try batch([note("1", store: "zone")], 1)
            }
            func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {}
        }
        #expect(try await Plain().stores() == nil)
        let database = try Database(root: url, server: Plain())
        try await database.sync(in: "zone")
        try await database.sync()
        #expect(try database.keys(in: "zone") == ["1"])
    }

    @Test func theStoresAreAskedAfterTheAccountAndBeforeFetching() async throws {
        let server = ScriptedServer<Int>()
        server.listed.withLock { $0 = [] }
        try await Database(root: url, server: server).sync()
        #expect(Array(server.calls.withLock { $0 }.prefix(3)) == ["account", "stores", "all"])
    }

    @Test func aListedStoreIsKept() async throws {
        let server = zoneServer()
        server.listed.withLock { $0 = ["zone"] }
        let database = try Database(root: url, server: server)
        try await database.sync(in: "zone")
        try await database.sync()
        #expect(try database.keys(in: "zone") == ["1"])
    }

    @Test func aSyncedStoreMissingFromTheListIsRemovedWithItsUnsentChanges() async throws {
        let server = zoneServer()
        let database = try Database(root: url, server: server)
        try await database.sync(in: "zone")
        try database.save([.insert(Note(id: "2", title: "B"), store: "zone")])
        server.listed.withLock { $0 = [] }
        server.sends.withLock { $0 = [] }
        try await database.sync()
        #expect(try !database.hasFile("zone"))
        #expect(server.sends.withLock { $0 }.isEmpty)
    }

    @Test func aStoreSyncedOnlyByTheFetchOfEveryStoreIsRemovedToo() async throws {
        let server = ScriptedServer<Int>(fetchAll: { _, batch in try batch([note("1", store: "zone")], 1) })
        server.listed.withLock { $0 = ["zone"] }
        let database = try Database(root: url, server: server)
        try await database.sync()
        #expect(try database.keys(in: "zone") == ["1"])
        // The server still fetching that store would refill it, so a second one that has nothing.
        let emptied = ScriptedServer<Int>()
        emptied.listed.withLock { $0 = [] }
        try await Database(root: url, server: emptied).sync()
        #expect(try !database.hasFile("zone"))
    }

    @Test func aStoreWhoseUploadWasConfirmedIsRemovedWhenMissing() async throws {
        let server = ScriptedServer<Int>(send: { changes, _, batch in try acceptAll(changes, batch) })
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "zone")])
        try await database.sync()
        server.listed.withLock { $0 = [] }
        try await database.sync()
        #expect(try !database.hasFile("zone"))
    }

    @Test func aStoreThatNeverSyncedIsKeptAndSent() async throws {
        let server = ScriptedServer<Int>()
        server.listed.withLock { $0 = [] }
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "new")])
        try await database.sync()
        #expect(try database.keys(in: "new") == ["1"])
        #expect(server.sends.withLock { $0 }.map { $0.map(\.row.id.key) } == [["1"]])
    }

    @Test func aStoreWhoseUploadFailedIsKeptNextTime() async throws {
        // The fetch saves a token, but the server never received anything.
        let server = ScriptedServer<Int>(fetch: { _, _, batch in try batch([], 1) }, send: { _, _, _ in throw Failure() })
        server.listed.withLock { $0 = [] }
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "new")])
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(try database.token(Int.self, in: "new") == 1)
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(try database.pendingKeys(in: "new") == ["1"])
    }

    @Test func theDefaultStoreIsNeverRemoved() async throws {
        let server = ScriptedServer<Int>(fetch: { _, storage, batch in
            guard storage == .default else { return }
            try batch([note("1")], 1)
        })
        let database = try Database(root: url, server: server)
        try await database.sync(in: .default)
        server.listed.withLock { $0 = [] }
        try await database.sync()
        #expect(try database.keys() == ["1"])
    }

    @Test func aListedStoreTheAppHasNeverSeenIsFetched() async throws {
        let server = ScriptedServer<Int>(fetch: { _, storage, batch in
            guard storage == "remote" else { return }
            try batch([note("1", store: "remote")], 1)
        })
        server.listed.withLock { $0 = ["remote"] }
        let database = try Database(root: url, server: server)
        try await database.sync()
        #expect(try database.keys(in: "remote") == ["1"])
        #expect(server.calls.withLock { $0 }.contains(#""remote""#))
    }

    @Test func syncingOneStoreNeverFetchesAnUnlistedStoreWithNothingToSend() async throws {
        let server = zoneServer()
        let database = try Database(root: url, server: server)
        try await database.sync(in: "zone")
        server.listed.withLock { $0 = [] }
        server.calls.withLock { $0 = [] }
        try await database.sync(in: "zone")
        #expect(try !database.hasFile("zone"))
        #expect(server.calls.withLock { $0 } == ["account", "stores", "all"])
    }

    @Test func syncingOneUnlistedStoreThatNeverSyncedStillSendsIt() async throws {
        let server = ScriptedServer<Int>()
        server.listed.withLock { $0 = [] }
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "new")])
        try await database.sync(in: "new")
        #expect(server.sends.withLock { $0 }.count == 1)
    }

    @Test func storesThatFailStopTheSyncAndKeepEverything() async throws {
        let server = zoneServer()
        let database = try Database(root: url, server: server)
        try await database.sync(in: "zone")
        server.storesFail.withLock { $0 = true }
        server.calls.withLock { $0 = [] }
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(server.calls.withLock { $0 } == ["account"])
        #expect(try database.keys(in: "zone") == ["1"])
    }

    @Test func forgettingTheServerKeepsAStoreMissingFromTheList() async throws {
        let server = zoneServer()
        let database = try Database(root: url, server: server)
        try await database.sync(in: "zone")
        try database.removeAll(keepingValues: true)
        server.listed.withLock { $0 = [] }
        try await database.sync()
        // Kept and fetched again: a removed store would have been skipped.
        #expect(try database.keys(in: "zone") == ["1"])
    }

    // MARK: Fetch: every store at once

    @Test func theFetchOfEveryStoreRunsFirstOncePerSync() async throws {
        let server = ScriptedServer<Int>()
        let database = try Database(root: url, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: "a")])
        try await database.sync()
        let calls = server.calls.withLock { $0 }.filter { $0 != "account" }
        #expect(calls.first == "all")
        #expect(calls.filter { $0 == "all" }.count == 1)
        #expect(Set(calls.dropFirst()) == ["default", #""a""#, "send"])
    }

    @Test func syncingOneStoreStillFetchesEveryStoreFirst() async throws {
        let server = ScriptedServer<Int>()
        try await Database(root: nil, server: server).sync(in: "a")
        #expect(server.calls.withLock { $0 } == ["account", "all", #""a""#])
    }

    @Test func theTokenForEveryStoreIsKeptApartInTheDefaultStore() async throws {
        let server = ScriptedServer<Int>(fetchAll: { _, batch in try batch([], 5) }, fetch: { _, _, batch in try batch([], 1) })
        try await Database(root: url, server: server).sync()
        let database = try Database(root: url, server: server)
        #expect(try database.token(Int.self, in: nil) == 5)
        #expect(try database.token(Int.self, in: .default) == 1)
        try await database.sync()
        #expect(server.allTokens.withLock { $0 } == [nil, 5])
        #expect(server.tokens.withLock { $0 } == [nil, 1])
    }

    @Test func theFetchOfEveryStoreCanFillAnyStore() async throws {
        let server = ScriptedServer<Int>(fetchAll: { _, batch in try batch([note("1"), note("2", store: "zone")], 1) })
        let database = try Database(root: url, server: server)
        try await database.sync()
        #expect(try database.keys() == ["1"])
        #expect(try database.keys(in: "zone") == ["2"])
        #expect(try database.token(Int.self, in: nil) == 1)
        #expect(try database.token(Int.self, in: "zone") == nil)
    }

    @Test func aFetchOfEveryStoreThatFailsStopsTheSync() async throws {
        let server = ScriptedServer<Int>(fetchAll: { _, _ in throw Failure() })
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        await #expect(throws: Failure.self) { try await database.sync() }
        #expect(server.calls.withLock { $0 } == ["account", "all"])
    }

    @Test func forgettingTheDefaultStoreForgetsTheTokenForEveryStore() async throws {
        let server = ScriptedServer<Int>(fetchAll: { _, batch in try batch([], 5) })
        let database = try Database(root: url, server: server)
        try await database.sync()
        try database.removeAll(keepingValues: true, in: "other")
        #expect(try database.token(Int.self, in: nil) == 5)
        try database.removeAll(keepingValues: true, in: .default)
        #expect(try database.token(Int.self, in: nil) == nil)
        try await database.sync()
        try database.removeAll(keepingValues: false)
        #expect(try database.token(Int.self, in: nil) == nil)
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
