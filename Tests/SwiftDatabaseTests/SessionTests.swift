import Foundation
import Observation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server with a token per key, as a server with several cursors keeps them.
struct KeyedServer: SyncableServer {
    typealias Token = Int
    typealias Tag = String

    /// Why the server refused a value.
    struct Failure: Error, Codable, Hashable {
        var code: Int
    }

    func fetchChanges(into session: Database<KeyedServer>.Session) async throws {}
    func sendChanges(from session: Database<KeyedServer>.Session) async throws {}
}

private typealias Snapshot = Database<KeyedServer>.Snapshot

private func id(_ key: String, in zone: Zone = .default) -> Database<KeyedServer>.Snapshot.ID {
    Database<KeyedServer>.Snapshot.ID(type: "Note", id: key, zone: zone)
}

private func row(_ key: String, _ title: String, tag: String, in zone: Zone = .default) -> Snapshot {
    Snapshot(id: id(key, in: zone), json: Data(#"{"id":"\#(key)","title":"\#(title)"}"#.utf8), tag: tag)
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
            batch.merge(snapshot: row("1", "A", tag: "01"))
            batch.save(token: 1)
        }
        try session.transaction { $0.merge(snapshot: row("2", "B", tag: "01")) }
        #expect(try session.token() == 1)
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
    }

    @Test func aBatchThatThrowsWritesNothing() throws {
        #expect(throws: DatabaseError.self) {
            try session.transaction { (batch) throws(DatabaseError) in
                batch.merge(snapshot: row("1", "A", tag: "01"))
                throw DatabaseError.table(code: 1, message: "stop")
            }
        }
        #expect(try session.fetch(id: id("1")) == nil)
    }

    @Test func fetchFindsStoredAndPendingRows() throws {
        try session.transaction { $0.merge(snapshot: row("3", "C", tag: "07")) }
        try database.transaction { $0.insert([Note(id: "1", title: "A"), Note(id: "2", title: "B")]) }
        #expect(try session.fetch(pending: [id("1"), id("3")]).map(\.id) == [id("1")])
        #expect(try session.fetch(pending: [Database<KeyedServer>.Snapshot.ID]()).isEmpty)
        #expect(try session.fetch(id: id("3"))?.tag == "07")
        #expect(try session.fetch(id: id("9")) == nil)
    }

    @Test func rebaseMovesTheBaseAndKeepsTheValue() throws {
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let sent = try #require(try session.pending().first)
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        try session.transaction { $0.rebase(snapshot: Snapshot(id: sent.id, json: sent.json, tag: "01")) }
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "B"))
        let pending = try session.pending()
        #expect(pending.map(\.tag) == ["01"])
        try session.transaction { $0.rebase(snapshot: Snapshot(id: sent.id, json: pending[0].json, tag: "02")) }
        #expect(try session.pending().isEmpty)
    }

    @Test func rebaseReturnsWhatItCouldNot() throws {
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let broken = Snapshot(id: id("1"), json: Data("not JSON".utf8), tag: "01")
        #expect(try session.transaction { $0.rebase(snapshot: broken) } == [broken])
        #expect(try session.fetch(pending: [id("1")]).count == 1)
    }

    @Test func rebasingOntoNothingSendsAValueAgainAsNew() throws {
        try session.transaction { batch in
            batch.merge(snapshot: row("1", "A", tag: "01"))
            batch.merge(snapshot: row("2", "B", tag: "01"))
        }
        try database.transaction { $0.delete(Note.self, id: "2") }
        try session.transaction { batch in
            batch.rebase(id: id("1"))
            batch.rebase(snapshot: Snapshot(id: id("2"), json: nil, tag: nil))   // the same, spelled out
        }
        let pending = try session.pending()
        #expect(pending.map(\.id) == [id("1")])
        #expect(pending.first?.tag == nil)
        #expect(try session.fetch(id: id("2")) == nil)
    }

    @Test func revertSetsTheValueBackToTheBase() throws {
        try session.transaction { $0.merge(snapshot: row("1", "A", tag: "01")) }
        try database.transaction { $0.insert([Note(id: "1", title: "B"), Note(id: "2", title: "New")]) }
        try session.transaction { batch in
            batch.revert(id: id("1"))
            batch.revert(id: id("2"))
        }
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try session.fetch(id: id("1"))?.tag == "01")
        #expect(try database.fetch(Note.self, id: "2") == nil)
        #expect(try session.pending().isEmpty)
    }

    @Test func deleteKeepsARowTheServerNeverHad() throws {
        try session.transaction { $0.merge(snapshot: row("1", "A", tag: "01")) }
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
            batch.merge(snapshot: row("1", "A", tag: "01", in: "work"))
            batch.merge(snapshot: row("2", "B", tag: "01"))
        }
        try session.transaction { $0.rebase(zone: "work") }
        #expect(try session.pending().map(\.id) == [id("1", in: "work")])
        #expect(try session.fetch(id: id("2"))?.tag == "01")
        try session.transaction { $0.delete(zone: "work") }
        #expect(try session.fetch(id: id("1", in: "work")) == nil)
        #expect(try session.fetch(id: id("2")) != nil)
    }

    @Test func rebaseAllSendsEveryValueAgainAsNewAndKeepsTheTokens() throws {
        try session.transaction { batch in
            batch.merge(snapshot: row("1", "A", tag: "01", in: "work"))
            batch.merge(snapshot: row("2", "B", tag: "01"))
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

    @Test func aFailureIsKeptUntilAnotherWrite() throws {
        let tooLarge = KeyedServer.Failure(code: 7)
        try session.transaction { $0.merge(snapshot: row("1", "A", tag: "01")) }
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        try session.transaction { batch in
            batch.save(failure: tooLarge, for: id("1"))
            batch.save(failure: tooLarge, for: id("9"))
        }
        #expect(try session.pending().map(\.failure) == [tooLarge])
        #expect(try session.fetch(id: id("9")) == nil)
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "B"))
        try database.transaction { $0.insert(Note(id: "1", title: "C")) }
        #expect(try session.fetch(id: id("1"))?.failure == nil)
        try session.transaction { $0.save(failure: tooLarge, for: id("1")) }
        try session.transaction { $0.merge(snapshot: row("1", "D", tag: "02")) }
        #expect(try session.fetch(id: id("1"))?.failure == nil)
    }

    @Test func savingAFailureNamesTheValueOnlyWhenItChanges() throws {
        try session.transaction { $0.merge(snapshot: row("1", "A", tag: "01")) }
        let named = Mutex<[Set<Database<KeyedServer>.Snapshot.ID>]>([])
        let observer = database.observe { transaction in named.withLock { $0.append(transaction.ids) } }
        try session.transaction { $0.save(failure: KeyedServer.Failure(code: 7), for: id("1")) }
        try session.transaction { $0.save(failure: KeyedServer.Failure(code: 7), for: id("1")) }
        try session.transaction { $0.save(failure: KeyedServer.Failure(code: 8), for: id("1")) }
        try session.transaction { $0.save(failure: nil, for: id("1")) }
        try session.transaction { $0.save(failure: nil, for: id("9")) }
        database.waitForObservers()
        let ids: [Set<Database<KeyedServer>.Snapshot.ID>] = named.withLock { $0 }.filter { !$0.isEmpty }
        #expect(ids == [[id("1")], [id("1")], [id("1")]], "Saved, changed and cleared. The same one again, or none where none was, is no change.")
        _ = observer
    }

    @Test func aFailureAnotherVersionCannotReadIsNone() throws {
        try session.transaction { $0.merge(snapshot: row("1", "A", tag: "01")) }
        try database.execute(#"UPDATE "values" SET error = ? WHERE type = 'Note' AND id = '"1"'"#, [Data("not json".utf8)])
        let stored = try #require(try session.fetch(id: id("1")))
        #expect(stored.failure == nil)
        #expect(stored.json != nil, "The value itself still reads.")
    }

    @MainActor @Test func aContextReadsAFailureAndHearsItChange() async throws {
        let note = Note(id: "1", title: "A")
        try database.transaction { $0.insert(note) }
        let context = Database<KeyedServer>.Context(database)
        #expect(try context.failure(of: note) == nil)
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.failure(of: note)
        } onChange: {
            changed.withLock { $0 = true }
        }
        try session.transaction { $0.save(failure: KeyedServer.Failure(code: 7), for: id("1")) }
        database.waitForObservers()
        for _ in 0..<10_000 where !changed.withLock({ $0 }) { await Task.yield() }
        let didChange: Bool = changed.withLock { $0 }
        #expect(didChange)
        #expect(try context.failure(of: note) == KeyedServer.Failure(code: 7))
        #expect(try context.failure(of: note, in: "work") == nil, "Another zone's value.")
        #expect(throws: KeyedServer.Failure(code: 7)) {
            if let failure = try context.failure(of: note) { throw failure }
        }
        context.insert(Note(id: "1", title: "B"))
        #expect(try context.failure(of: note) == KeyedServer.Failure(code: 7), "A draft keeps it.")
        try context.save()
        #expect(try context.failure(of: note) == nil, "Saving clears it.")
    }

    @Test func deleteAllDeletesEveryRowAndToken() throws {
        try session.transaction { batch in
            batch.merge(snapshot: row("1", "A", tag: "01", in: "work"))
            batch.save(token: 1, for: "private")
        }
        try database.transaction { $0.insert(Note(id: "2", title: "New")) }
        try session.transaction { $0.deleteAll() }
        #expect(try database.ids().isEmpty)
        #expect(try session.tokens().isEmpty)
    }

    @Test func aBatchIsObservedOnceAndARebaseAsConfirmed() throws {
        let seen = Mutex<[Set<Database<KeyedServer>.Snapshot.ID>]>([])
        let confirmed = Mutex<[Set<Database<KeyedServer>.Snapshot.ID>]>([])
        let observer = database.observe { transaction in
            seen.withLock { $0.append(transaction.ids) }
            confirmed.withLock { $0.append(transaction.confirmed) }
        }
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let sent = try session.pending()
        try session.transaction { batch in
            for row in sent { batch.rebase(snapshot: Snapshot(id: row.id, json: row.json, tag: "01")) }
        }
        try session.transaction { batch in
            batch.merge(snapshot: row("2", "B", tag: "01"))
            batch.merge(snapshot: row("3", "C", tag: "01"))
        }
        database.waitForObservers()
        #expect(seen.withLock { $0 } == [[id("1")], [], [id("2"), id("3")]])
        #expect(confirmed.withLock { $0 } == [[], [id("1")], []], "The value is unchanged, its tag is new.")
        _ = observer
    }

    @Test func aServerFetchesEveryRowOfATypeInAZone() throws {
        try database.transaction { batch in
            batch.insert(Note(id: "1", title: "A"))
            batch.insert(Note(id: "2", title: "B"))
            batch.insert(Note(id: "3", title: "A"), in: "work")
            batch.insert(Note(id: "4", title: "A"))
        }
        try database.transaction { $0.delete(Note.self, id: "4") }
        #expect(try session.fetch("Note", in: .default).map(\.id) == [id("1"), id("2")], "A removal is left out.")
        #expect(try session.fetch("Note", in: "work").map(\.id) == [id("3", in: "work")])
        #expect(try session.fetch("Tag", in: .default).isEmpty)
    }
}

/// A server joining values with their references through `Session.fetch(_:in:)`.
@MainActor
struct SessionReferenceTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    @Test func aServerFindsEveryReferenceOfAValue() throws {
        let database = try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil)
        let context = LocalDatabase.Context(database)
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.insert(Tag(id: 2), into: Note(id: "n1").tags)
        try context.insert(Tag(id: 3), into: Note(id: "n2").tags)
        try context.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
        try context.save()
        let note: String = JSONRepresentation.string("n1").text
        let references: [Relationship.Reference] = try LocalDatabase.Session(database: database).fetch("Reference", in: "Default").map {
            try JSONDecoder().decode(Relationship.Reference.self, from: #require($0.json))
        }
        #expect(references.count == 4)
        let held: [Relationship.Reference] = references.filter { $0.source.id == note || $0.target.id == note }
        #expect(held.count == 3)
        #expect(Set(held.map(\.source.type)) == ["Note", "Folder"])
    }
}
