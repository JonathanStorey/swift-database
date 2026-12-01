import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose tokens count pages: token `n` covers the first `n` pages.
private final class PagedServer: SyncableServer {
    typealias Identifier = RecordID<String?>
    typealias Token = Int
    typealias Row = Database<PagedServer>.Row
    struct Failure: Error {}

    let pages: [[Row]]
    /// Identifiers each page removes, by page index.
    let removals: [Int: [Identifier]]
    /// The page that throws instead of being saved, counted from 1.
    let failingPage: Int?
    /// A zone removed by the next fetch, if any.
    let removedZone = Mutex<String??>(nil)
    /// The zones the server lists.
    let listed = Mutex<Set<String?>>([])
    /// The zones the server lists once a fetch ends, as if another device made a zone during the sync.
    let listedAfterFetch = Mutex<Set<String?>?>(nil)
    /// Each fetch's token, in order.
    let tokens = Mutex<[Int?]>([])

    init(_ pages: [[Row]], removals: [Int: [Identifier]] = [:], failingPage: Int? = nil) {
        self.pages = pages
        self.removals = removals
        self.failingPage = failingPage
    }

    func fetchChanges(into session: Database<PagedServer>.Session) async throws {
        try session.follow(zones: listed.withLock { $0 })
        let token = try session.token()
        tokens.withLock { $0.append(token) }
        if let zone = removedZone.withLock({ $0 }) { try session.remove(zone: zone) }
        for number in (token ?? 0)..<pages.count {
            if number + 1 == failingPage { throw Failure() }
            let removed = (removals[number] ?? []).map { Row(id: $0, json: nil, tag: nil) }
            try session.save(rows: pages[number] + removed, token: number + 1)
        }
        // Caught up: an empty page still saves the latest token.
        try session.save(rows: [], token: pages.count)
        if let zones = listedAfterFetch.withLock({ $0 }) { listed.withLock { $0 = zones } }
    }

    func sendChanges(from session: Database<PagedServer>.Session) async throws {
        try session.follow(zones: listed.withLock { $0 })
    }
}

/// A server whose account the test sets, which fails to answer when `failing` is set.
private final class AccountServer: SyncableServer {
    typealias Identifier = RecordID<String?>
    typealias Token = Int
    struct Failure: Error {}

    let current = Mutex<String?>(nil)
    let failing = Mutex(false)
    let fetches = Mutex(0)

    func fetchChanges(into session: Database<AccountServer>.Session) async throws {
        if failing.withLock({ $0 }) { throw Failure() }
        try session.follow(account: current.withLock { $0 })
        fetches.withLock { $0 += 1 }
    }

    func sendChanges(from session: Database<AccountServer>.Session) async throws {}
}

/// A server that sends each `Link` with the title of the `Note` with the same id, read while sending.
private final class RelationServer: SyncableServer {
    typealias Identifier = RecordID<String?>
    typealias Token = Int
    typealias Row = Database<RelationServer>.Row

    /// What the server keeps for one row.
    struct Record: Sendable {
        var row: Row
        var related: String?
    }

    let sent = Mutex<[Record]>([])

    func fetchChanges(into session: Database<RelationServer>.Session) async throws {}

    func sendChanges(from session: Database<RelationServer>.Session) async throws {
        let records = try session.pending().map { row in
            guard row.id.type == "Link" else { return Record(row: row) }
            let note = try session.fetch(id: Identifier(type: "Note", id: row.id.id, zone: row.id.zone))?.json
                .flatMap { try? JSONDecoder().decode(Note.self, from: $0) }
            return Record(row: row, related: note?.title)
        }
        sent.withLock { $0 += records }
        try session.confirm(records.map(\.row))
    }
}

/// A value that points at the `Note` with the same id.
private struct Link: Codable, Identifiable {
    var id: String
}

private func note(_ key: String) -> PagedServer.Row {
    serverRow(key, json: Data(#"{"id":"\#(key)","title":"A"}"#.utf8), tag: nil)
}

struct SyncTests {
    let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database.sqlite")

    // MARK: Pages and tokens

    @Test func savesEveryPageAndItsToken() async throws {
        let server = PagedServer([[note("1")], [note("2"), note("3")]])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        #expect(try database.execute(#"SELECT id ->> '$.id' FROM "values" ORDER BY 1"#).map { $0[0] } == ["1", "2", "3"])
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
        await #expect(throws: PagedServer.Failure.self) { try await database.sync() }
        #expect(try database.token() == 2)
        #expect(try database.ids().count == 2)
    }

    @Test func anUnreadableTokenFetchesEverything() async throws {
        let server = PagedServer([[note("1")]])
        let database = try Database(for: [], server: server, file: nil)
        try database.execute(#"INSERT INTO sync (name, value) VALUES ('token', '"not a number"')"#)
        try await database.sync()
        #expect(server.tokens.withLock { $0 } == [nil])
    }

    @Test func removingAllForgetsTheToken() async throws {
        let server = PagedServer([[note("1")]])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        try database.removeAll(keepingValues: true)
        #expect(try database.token() == nil)
        try await database.sync()
        try database.removeAll(keepingValues: false)
        #expect(try database.token() == nil)
        #expect(try database.ids().isEmpty)
    }

    @Test func aPageRemovesTheIdentifiersItNames() async throws {
        let server = PagedServer([[note("1"), note("2")], []], removals: [1: [RecordID<String?>(type: "Note", id: "1", zone: nil)]])
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        #expect(try database.execute(#"SELECT id ->> '$.id' FROM "values""#).map { $0[0] } == ["2"])
    }

    @Test func aZoneRemovedOnTheServerIsRemovedHere() async throws {
        let server = PagedServer([])
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.save(Note(id: "1", title: "A"), in: "work")
        try database.save(Note(id: "1", title: "A"), in: "home")
        server.removedZone.withLock { $0 = .some("work") }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "1", in: "home") != nil)
    }

    // MARK: Listed zones

    @Test func aZoneTheServerNoLongerListsIsRemovedWithItsUnsentChanges() async throws {
        let server = PagedServer([])
        let database = try Database(for: [Note.self], server: server, file: nil)
        server.listed.withLock { $0 = [nil, "work", "home"] }
        try await database.sync()
        try database.save(server: [serverRow("1", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: Data([1]), zone: "work")])
        try database.save(Note(id: "2", title: "B"), in: "work")
        try database.save(server: [serverRow("1", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: Data([1]), zone: "home")])
        server.listed.withLock { $0 = [nil, "home"] }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "2", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "1", in: "home") != nil)
    }

    @Test func aZoneNeverListedIsKeptSoTheServerCanCreateIt() async throws {
        let server = PagedServer([])
        let database = try Database(for: [Note.self], server: server, file: nil)
        server.listed.withLock { $0 = ["home"] }
        try await database.sync()
        try database.save(Note(id: "1", title: "A"), in: "new")
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1", in: "new") != nil)
    }

    @Test func theDefaultZoneIsRemovedOnlyWhenTheServerDropsIt() async throws {
        let server = PagedServer([[note("1")]])
        let database = try Database(for: [Note.self], server: server, file: nil)
        server.listed.withLock { $0 = [nil] }
        try await database.sync()
        #expect(try database.ids().count == 1)
        server.listed.withLock { $0 = ["work"] }
        try await database.sync()
        #expect(try database.ids().isEmpty)
    }

    @Test func anEmptyListRemovesNothing() async throws {
        let server = PagedServer([[note("1")]])
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try await database.sync()
        #expect(try database.ids().count == 1)
    }

    @Test func aZoneCreatedDuringASyncIsNoticedWhenRemoved() async throws {
        let server = PagedServer([])
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.save(Note(id: "1", title: "Packing"), in: "trip")
        server.listed.withLock { $0 = [nil] }
        server.listedAfterFetch.withLock { $0 = [nil, "trip"] }
        try await database.sync()
        server.listedAfterFetch.withLock { $0 = nil }
        server.listed.withLock { $0 = [nil] }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1", in: "trip") == nil)
    }

    @Test func removingAllForgetsTheListedZones() async throws {
        let server = PagedServer([])
        let database = try Database(for: [Note.self], server: server, file: nil)
        server.listed.withLock { $0 = ["work"] }
        try await database.sync()
        try database.removeAll(keepingValues: true)
        try database.save(Note(id: "1", title: "A"), in: "work")
        server.listed.withLock { $0 = [] }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1", in: "work") != nil)
    }

    // MARK: Accounts

    @Test func theFirstAccountKeepsValuesSavedBeforeIt() async throws {
        let server = AccountServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.save(Note(id: "1", title: "A"))
        server.current.withLock { $0 = "alice" }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1") != nil)
    }

    @Test func theSameAccountKeepsEverything() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try database.save(Note(id: "1", title: "A"))
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "1") != nil)
    }

    @Test func switchingAccountsRemovesEverything() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try database.save(Note(id: "1", title: "A"))
        server.current.withLock { $0 = "bob" }
        try await database.sync()
        #expect(try database.ids().isEmpty)
    }

    @Test func signingOutRemovesEverythingAndTheNextAccountStartsClean() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try database.save(Note(id: "1", title: "A"))
        server.current.withLock { $0 = nil }
        try await database.sync()
        #expect(try database.ids().isEmpty)
        try database.save(Note(id: "2", title: "B"))
        server.current.withLock { $0 = "bob" }
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "2") != nil)
    }

    @Test func theAccountSurvivesRelaunch() async throws {
        let server = AccountServer()
        server.current.withLock { $0 = "alice" }
        try await Database(for: [Note.self], server: server, file: file).sync()
        try Database(for: [Note.self], server: server, file: file).save(Note(id: "1", title: "A"))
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
        try database.save(Note(id: "1", title: "A"))
        server.failing.withLock { $0 = true }
        await #expect(throws: AccountServer.Failure.self) { try await database.sync() }
        #expect(server.fetches.withLock { $0 } == 1)
        #expect(try database.fetch(Note.self, id: "1") != nil)
    }

    // MARK: Sending

    @Test func aServerReadsOtherStoredValuesWhileSending() async throws {
        let server = RelationServer()
        let database = try Database(for: [Note.self, Link.self], server: server, file: nil)
        try database.save(Note(id: "groceries", title: "Milk and eggs"), in: "home")
        try database.save(Link(id: "groceries"), in: "home")
        try await database.sync()
        let link = try #require(server.sent.withLock { $0 }.first { $0.row.id.type == "Link" })
        #expect(link.related == "Milk and eggs")
        #expect(try database.pending().isEmpty)
    }
}
