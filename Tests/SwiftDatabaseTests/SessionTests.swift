import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing

/// A server with a token per key, as a server with several cursors keeps them.
struct KeyedServer: SyncableServer {
    typealias Zone = String?
    typealias Token = Int

    func fetchChanges(into session: Database<KeyedServer>.Session) async throws {}
    func sendChanges(from session: Database<KeyedServer>.Session) async throws {}
}

private typealias Row = Database<KeyedServer>.Row

private func id(_ key: String, in zone: String? = nil) -> Database<KeyedServer>.Row.ID {
    Database<KeyedServer>.Row.ID(type: "Note", id: key, zone: zone)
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

    @Test func tokensAreSavedAndDeletedByKey() throws {
        try session.transaction { batch in
            batch.save(token: 1, for: "private")
            batch.save(token: 2, for: "shared")
        }
        #expect(try session.token(for: "private") == 1)
        #expect(try session.tokens() == ["private": 1, "shared": 2])
        try session.transaction { $0.save(token: nil, for: "private") }
        #expect(try session.tokens() == ["shared": 2])
        #expect(try session.token() == nil)
    }

    @Test func mergingRowsKeepsTheTokens() throws {
        try session.transaction { batch in
            batch.merge(row: row("1", "A", tag: 1))
            batch.save(token: 1)
        }
        try session.transaction { $0.merge(row: row("2", "B", tag: 1)) }
        #expect(try session.token() == 1)
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
    }

    @Test func aBatchThatThrowsWritesNothing() throws {
        #expect(throws: DatabaseError.self) {
            try session.transaction { (batch) throws(DatabaseError) in
                batch.merge(row: row("1", "A", tag: 1))
                throw DatabaseError(code: 1, message: "stop")
            }
        }
        #expect(try session.fetch(id: id("1")) == nil)
    }

    @Test func fetchFindsStoredAndPendingRows() throws {
        try session.transaction { $0.merge(row: row("3", "C", tag: 7)) }
        try database.transaction { $0.insert([Note(id: "1", title: "A"), Note(id: "2", title: "B")]) }
        #expect(try session.fetch(pending: [id("1"), id("3")]).map(\.id) == [id("1")])
        #expect(try session.fetch(pending: [Database<KeyedServer>.Row.ID]()).isEmpty)
        #expect(try session.fetch(id: id("3"))?.tag == Data([7]))
        #expect(try session.fetch(id: id("9")) == nil)
    }

    @Test func rebaseMovesTheBaseAndKeepsTheValue() throws {
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let sent = try #require(try session.pending().first)
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        try session.transaction { $0.rebase(row: Row(id: sent.id, json: sent.json, tag: Data([1]))) }
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "B"))
        let pending = try session.pending()
        #expect(pending.map(\.tag) == [Data([1])])
        try session.transaction { $0.rebase(row: Row(id: sent.id, json: pending[0].json, tag: Data([2]))) }
        #expect(try session.pending().isEmpty)
    }

    @Test func rebaseReturnsWhatItCouldNot() throws {
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let broken = Row(id: id("1"), json: Data("not JSON".utf8), tag: Data([1]))
        #expect(try session.transaction { $0.rebase(row: broken) } == [broken])
        #expect(try session.fetch(pending: [id("1")]).count == 1)
    }

    @Test func rebasingOntoNothingSendsAValueAgainAsNew() throws {
        try session.transaction { batch in
            batch.merge(row: row("1", "A", tag: 1))
            batch.merge(row: row("2", "B", tag: 1))
        }
        try database.transaction { $0.delete(Note.self, id: "2") }
        try session.transaction { batch in
            for key in ["1", "2"] { batch.rebase(row: Row(id: id(key), json: nil, tag: nil)) }
        }
        let pending = try session.pending()
        #expect(pending.map(\.id) == [id("1")])
        #expect(pending.first?.tag == nil)
        #expect(try session.fetch(id: id("2")) == nil)
    }

    @Test func revertSetsTheValueBackToTheBase() throws {
        try session.transaction { $0.merge(row: row("1", "A", tag: 1)) }
        try database.transaction { $0.insert([Note(id: "1", title: "B"), Note(id: "2", title: "New")]) }
        try session.transaction { batch in
            batch.revert(id: id("1"))
            batch.revert(id: id("2"))
        }
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try session.fetch(id: id("1"))?.tag == Data([1]))
        #expect(try database.fetch(Note.self, id: "2") == nil)
        #expect(try session.pending().isEmpty)
    }

    @Test func deleteKeepsARowTheServerNeverHad() throws {
        try session.transaction { $0.merge(row: row("1", "A", tag: 1)) }
        try database.transaction { $0.insert([Note(id: "1", title: "B"), Note(id: "2", title: "New")]) }
        try session.transaction { batch in
            batch.delete(id: id("1"))
            batch.delete(id: id("2"))
        }
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "New"))
    }

    @Test func zoneOperationsLeaveOtherZones() throws {
        try session.transaction { batch in
            batch.merge(row: row("1", "A", tag: 1, in: "work"))
            batch.merge(row: row("2", "B", tag: 1))
        }
        try session.transaction { $0.rebase(zone: "work") }
        #expect(try session.pending().map(\.id) == [id("1", in: "work")])
        #expect(try session.fetch(id: id("2"))?.tag == Data([1]))
        try session.transaction { $0.delete(zone: "work") }
        #expect(try session.fetch(id: id("1", in: "work")) == nil)
        #expect(try session.fetch(id: id("2")) != nil)
    }

    @Test func rebaseAllSendsEveryValueAgainAsNewAndKeepsTheTokens() throws {
        try session.transaction { batch in
            batch.merge(row: row("1", "A", tag: 1, in: "work"))
            batch.merge(row: row("2", "B", tag: 1))
            batch.save(token: 1)
        }
        try database.transaction { $0.delete(Note.self, id: "2") }
        try session.transaction { $0.rebaseAll() }
        let pending = try session.pending()
        #expect(pending.map(\.id) == [id("1", in: "work")])
        #expect(pending.first?.tag == nil)
        #expect(try session.fetch(id: id("2")) == nil)
        #expect(try session.token() == 1)
    }

    @Test func anErrorIsKeptUntilAnotherWrite() throws {
        try session.transaction { $0.merge(row: row("1", "A", tag: 1)) }
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        try session.transaction { batch in
            batch.save(error: Data([7]), for: id("1"))
            batch.save(error: Data([7]), for: id("9"))
        }
        #expect(try session.pending().map(\.error) == [Data([7])])
        #expect(try session.fetch(id: id("9")) == nil)
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "B"))
        try database.transaction { $0.insert(Note(id: "1", title: "C")) }
        #expect(try session.fetch(id: id("1"))?.error == nil)
        try session.transaction { $0.save(error: Data([7]), for: id("1")) }
        try session.transaction { $0.merge(row: row("1", "D", tag: 2)) }
        #expect(try session.fetch(id: id("1"))?.error == nil)
    }

    @Test func aFileWithoutTheErrorColumnGainsIt() throws {
        let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database.sqlite")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            let old = try Connection(path: file.path(percentEncoded: false))
            try old.execute(#"CREATE TABLE "values" (id TEXT PRIMARY KEY, value TEXT, revert TEXT, tag BLOB) STRICT, WITHOUT ROWID"#)
        }
        let database = try Database(for: [Note.self], server: KeyedServer(), file: file)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        #expect(try database.pending().map(\.error) == [nil])
    }

    @Test func deleteAllDeletesEveryRowAndToken() throws {
        try session.transaction { batch in
            batch.merge(row: row("1", "A", tag: 1, in: "work"))
            batch.save(token: 1, for: "private")
        }
        try database.transaction { $0.insert(Note(id: "2", title: "New")) }
        try session.transaction { $0.deleteAll() }
        #expect(try database.ids().isEmpty)
        #expect(try session.tokens().isEmpty)
    }

    @Test func aBatchIsObservedOnceAndARebaseNotAtAll() throws {
        let seen = Mutex<[Set<Database<KeyedServer>.Row.ID>]>([])
        let observer = database.observe { transaction in seen.withLock { $0.append(transaction.ids) } }
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let sent = try session.pending()
        try session.transaction { batch in
            for row in sent { batch.rebase(row: Row(id: row.id, json: row.json, tag: Data([1]))) }
        }
        try session.transaction { batch in
            batch.merge(row: row("2", "B", tag: 1))
            batch.merge(row: row("3", "C", tag: 1))
        }
        database.waitForObservers()
        #expect(seen.withLock { $0 } == [[id("1")], [id("2"), id("3")]])
        _ = observer
    }
}
