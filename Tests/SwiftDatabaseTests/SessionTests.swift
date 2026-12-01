import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing

/// A server whose token is a dictionary, as a server with several cursors keeps it.
private struct KeyedServer: SyncableServer {
    typealias Identifier = RecordID<String?>
    typealias Token = [String: Int]

    func fetchChanges(into session: Database<KeyedServer>.Session) async throws {}
    func sendChanges(from session: Database<KeyedServer>.Session) async throws {}
}

private typealias Row = Database<KeyedServer>.Row

private func id(_ key: String, in zone: String? = nil) -> RecordID<String?> {
    RecordID(type: "Note", id: key, zone: zone)
}

private func row(_ key: String, _ title: String, tag: UInt8, in zone: String? = nil) -> Row {
    Row(id: id(key, in: zone), json: Data(#"{"id":"\#(key)","title":"\#(title)"}"#.utf8), tag: Data([tag]))
}

struct SessionTests {
    let database: Database<KeyedServer>
    let session: Database<KeyedServer>.Session

    init() throws {
        database = try Database(for: [Note.self], server: KeyedServer(), file: nil)
        session = Database<KeyedServer>.Session(database: database)
    }

    @Test func withTokenChangesTheTokenInPlace() throws {
        try session.withToken { $0 = ["private": 1] }
        try session.withToken { $0?["shared"] = 2 }
        #expect(try session.token() == ["private": 1, "shared": 2])
        try session.withToken { $0 = nil }
        #expect(try session.token() == nil)
    }

    @Test func savingRowsAloneKeepsTheToken() throws {
        try session.save(rows: [row("1", "A", tag: 1)], token: ["private": 1])
        try session.save(rows: [row("2", "B", tag: 1)])
        #expect(try session.token() == ["private": 1])
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
    }

    @Test func fetchFindsStoredAndPendingRows() throws {
        try session.save(rows: [row("3", "C", tag: 7)])
        try database.save([Note(id: "1", title: "A"), Note(id: "2", title: "B")])
        #expect(try session.fetch(pending: [id("1"), id("3")]).map(\.id) == [id("1")])
        #expect(try session.fetch(pending: [RecordID<String?>]()).isEmpty)
        #expect(try session.fetch(id: id("3"))?.tag == Data([7]))
        #expect(try session.fetch(id: id("9")) == nil)
    }

    @Test func confirmReturnsWhatItCouldNot() throws {
        try database.save(Note(id: "1", title: "A"))
        let broken = Row(id: id("1"), json: Data("not JSON".utf8), tag: Data([1]))
        #expect(try session.confirm([broken]) == [broken])
        #expect(try session.fetch(pending: [id("1")]).count == 1)
    }

    @Test func revertDropsUnconfirmedChanges() throws {
        try session.save(rows: [row("1", "A", tag: 1)])
        try database.save([Note(id: "1", title: "B"), Note(id: "2", title: "New")])
        try session.revert([id("1"), id("2")])
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try session.fetch(id: id("1"))?.tag == Data([1]))
        #expect(try database.fetch(Note.self, id: "2") == nil)
        #expect(try session.pending().isEmpty)
    }

    @Test func forgetSendsAValueAgainAsNew() throws {
        try session.save(rows: [row("1", "A", tag: 1), row("2", "B", tag: 1)])
        try database.remove(Note.self, id: "2")
        try session.forget([id("1"), id("2")])
        let pending = try session.pending()
        #expect(pending.map(\.id) == [id("1")])
        #expect(pending.first?.tag == nil)
        #expect(try session.fetch(id: id("2")) == nil)
    }

    @Test func removingAllInAZoneLeavesOtherZones() throws {
        try session.save(rows: [row("1", "A", tag: 1, in: "work"), row("2", "B", tag: 1)])
        try session.removeAll(keepingValues: true, in: "work")
        #expect(try session.pending().map(\.id) == [id("1", in: "work")])
        #expect(try session.fetch(id: id("2"))?.tag == Data([1]))
        try session.removeAll(keepingValues: false, in: "work")
        #expect(try session.fetch(id: id("1", in: "work")) == nil)
        #expect(try session.fetch(id: id("2")) != nil)
    }
}
