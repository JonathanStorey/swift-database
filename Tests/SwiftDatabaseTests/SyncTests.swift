import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose tokens count pages: token `n` covers the first `n` pages.
private final class PagedServer: SyncableServer {
    typealias Identifier = RecordID<String?>
    typealias Row = Database<PagedServer>.Row
    struct Failure: Error {}

    let pages: [[Row]]
    /// Identifiers each page removes, by page index.
    let removals: [Int: [Identifier]]
    /// The page that throws instead of being saved, counted from 1.
    let failingPage: Int?
    /// A zone removed by the next fetch, if any.
    let removedZone = Mutex<String??>(nil)
    /// What `allZones` answers.
    let listed = Mutex<Set<String?>>([])
    /// What `allZones` answers once a fetch ends, as if another device made a zone during the sync.
    let listedAfterFetch = Mutex<Set<String?>?>(nil)

    var allZones: Set<String?> { listed.withLock { $0 } }
    /// Each fetch's token, in order.
    let tokens = Mutex<[Int?]>([])

    init(_ pages: [[Row]], removals: [Int: [Identifier]] = [:], failingPage: Int? = nil) {
        self.pages = pages
        self.removals = removals
        self.failingPage = failingPage
    }

    func fetch(since token: Int?, into page: Database<PagedServer>.Page) async throws {
        tokens.withLock { $0.append(token) }
        if let zone = removedZone.withLock({ $0 }) { try page.remove(zone: zone) }
        for number in (token ?? 0)..<pages.count {
            if number + 1 == failingPage { throw Failure() }
            try page.save(pages[number], removing: removals[number] ?? [], through: number + 1)
        }
        // Caught up: an empty page still saves the latest token.
        try page.save([], through: pages.count)
        if let zones = listedAfterFetch.withLock({ $0 }) { listed.withLock { $0 = zones } }
    }

    func send(_ rows: [Row], batch: @Sendable ([Row]) throws -> Void) async throws {}
}

/// A server whose account the test sets, which fails to answer when `failing` is set.
private final class AccountServer: SyncableServer {
    typealias Identifier = RecordID<String?>
    struct Failure: Error {}

    let current = Mutex<String?>(nil)
    let failing = Mutex(false)
    let fetches = Mutex(0)

    var account: String? {
        get throws {
            if failing.withLock({ $0 }) { throw Failure() }
            return current.withLock { $0 }
        }
    }

    func fetch(since token: Int?, into page: Database<AccountServer>.Page) async throws {
        fetches.withLock { $0 += 1 }
    }

    func send(_ rows: [Database<AccountServer>.Row], batch: @Sendable ([Database<AccountServer>.Row]) throws -> Void) async throws {}
}

/// A server whose entity for a `Link` carries the title of the `Note` with the same id, read while encoding, and
/// which cannot decode an entity of type `"Bad"`.
private final class RelationServer: SyncableServer {
    typealias Identifier = RecordID<String?>
    typealias Row = Database<RelationServer>.Row

    struct Entity: Sendable {
        var row: Row
        var related: String?
    }

    struct Failure: Error {}

    let sent = Mutex<[Entity]>([])
    let incoming: [Entity]

    init(incoming: [Entity] = []) { self.incoming = incoming }

    func encode(_ row: Row, schemas: [String: JSONSchema], reading: (Identifier) throws -> Data?) throws -> [Entity] {
        guard row.id.type == "Link" else { return [Entity(row: row)] }
        let note = try reading(Identifier(type: "Note", id: row.id.id, zone: row.id.zone)).flatMap { try? JSONDecoder().decode(Note.self, from: $0) }
        return [Entity(row: row, related: note?.title)]
    }

    func decode(_ entity: Entity, schemas: [String: JSONSchema]) throws -> [Row] {
        if entity.row.id.type == "Bad" { throw Failure() }
        return [entity.row]
    }

    func fetch(since token: Int?, into page: Database<RelationServer>.Page) async throws {
        try page.save(incoming, through: 1)
    }

    func send(_ entities: [Entity], batch: @Sendable ([Entity]) throws -> Void) async throws {
        sent.withLock { $0 += entities }
        try batch(entities)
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

    @Test func aServerWithoutZonesListsTheDefaultZone() async throws {
        struct Unzoned: SyncableServer {
            typealias Identifier = RecordID<DefaultZone>
            typealias Token = Never
        }
        #expect(try await Unzoned().allZones == [.default])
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

    // MARK: Entities

    @Test func encodingReadsOtherStoredValues() async throws {
        let server = RelationServer()
        let database = try Database(for: [Note.self, Link.self], server: server, file: nil)
        try database.save(Note(id: "groceries", title: "Milk and eggs"), in: "home")
        try database.save(Link(id: "groceries"), in: "home")
        try await database.sync()
        let link = try #require(server.sent.withLock { $0 }.first { $0.row.id.type == "Link" })
        #expect(link.related == "Milk and eggs")
        #expect(try database.pending().isEmpty)
    }

    @Test func anEntityThatCannotBeDecodedIsSkipped() async throws {
        typealias Entity = RelationServer.Entity
        let server = RelationServer(incoming: [
            Entity(row: serverRow("1", type: "Bad", json: Data(#"{"id":"1"}"#.utf8), tag: nil)),
            Entity(row: serverRow("2", json: Data(#"{"id":"2","title":"B"}"#.utf8), tag: nil)),
        ])
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        #expect(try database.ids().count == 1)
        #expect(try database.token() == 1)
    }
}
