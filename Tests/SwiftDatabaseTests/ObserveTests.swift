import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing

/// Every transaction an observer was handed, in order.
private final class Recorder: Sendable {
    let transactions = Mutex<[TaggedDatabase.Transaction]>([])
    var all: [TaggedDatabase.Transaction] { transactions.withLock { $0 } }

    func observe(_ database: TaggedDatabase) -> TaggedDatabase.Observer {
        database.observe { transaction in self.transactions.withLock { $0.append(transaction) } }
    }
}

private func id(_ key: String, in zone: Zone = .default) -> TaggedDatabase.Snapshot.ID {
    TaggedDatabase.Snapshot.ID(type: "Note", id: key, zone: zone)
}

struct ObserveTests {
    @Test func eachAppWriteIsOneTransactionByTheApp() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let recorder = Recorder()
        let observer = recorder.observe(database)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try database.transaction { batch in
            batch.insert(Note(id: "2", title: "B"))
            batch.delete(Note.self, id: "1")
        }
        database.waitForObservers()
        #expect(recorder.all.map(\.ids) == [[id("1")], [id("1"), id("2")]])
        #expect(recorder.all.allSatisfy { $0.author == nil })
        _ = observer
    }

    @Test func aTransactionsIdsMatchAValueByItsType() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let recorder = Recorder()
        let observer = recorder.observe(database)
        try database.transaction { $0.insert(Note(id: "1", title: "A"), in: "work") }
        database.waitForObservers()
        let ids: Set<TaggedDatabase.Snapshot.ID> = try #require(recorder.all.first?.ids)
        #expect(ids.contains(.init(Note.self, id: "1", zone: "work")))
        #expect(!ids.contains(.init(Note.self, id: "1")))
        #expect(TaggedDatabase.Snapshot.ID(Note.self, id: "1", zone: "work") == id("1", in: "work"))
        _ = observer
    }

    @Test func serverWritesNameTheServer() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let recorder = Recorder()
        let observer = recorder.observe(database)
        try database.save(server: [serverRow("1", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01")])
        database.waitForObservers()
        #expect(recorder.all.map(\.ids) == [[id("1")]])
        #expect(recorder.all.first?.author == "Tagged")
        _ = observer
    }

    @Test func removingAZoneReportsEachValueInIt() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A"), in: "work") }
        try database.transaction { $0.insert(Note(id: "2", title: "B"), in: "work") }
        try database.transaction { $0.insert(Note(id: "1", title: "C")) }
        let recorder = Recorder()
        let observer = recorder.observe(database)
        try database.transaction { $0.delete(zone: "work") }
        try TaggedDatabase.Session(database: database).transaction { $0.deleteAll() }
        database.waitForObservers()
        #expect(recorder.all.map(\.ids) == [[id("1", in: "work"), id("2", in: "work")], [id("1")]])
        _ = observer
    }

    @Test func nothingChangedReportsNothing() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let recorder = Recorder()
        let observer = recorder.observe(database)
        try database.transaction { $0.delete(zone: "empty") }
        try database.transaction { $0.insert([Note]()) }
        database.waitForObservers()
        #expect(recorder.all.isEmpty)
        _ = observer
    }

    @Test func anUnchangedInsertAndADeletionOfNothingReportNothing() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let modified: Date? = try database.fetch(id: .init(Note.self, id: "1"))?.modified
        let recorder = Recorder()
        let observer = recorder.observe(database)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try database.transaction { $0.delete(Note(id: "2", title: "")) }
        database.waitForObservers()
        #expect(recorder.all.isEmpty)
        #expect(try database.fetch(id: .init(Note.self, id: "1"))?.modified == modified, "Not later, so it wins no conflict.")
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        database.waitForObservers()
        #expect(recorder.all.count == 1)
        _ = observer
    }

    @Test func releasingTheObserverStopsIt() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let recorder = Recorder()
        var observer: TaggedDatabase.Observer? = recorder.observe(database)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        database.waitForObservers()
        observer = nil
        try database.transaction { $0.insert(Note(id: "2", title: "B")) }
        database.waitForObservers()
        #expect(recorder.all.count == 1)
        _ = observer
    }

    @Test func aHandlerCanReadAndWriteInOrder() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let seen = Mutex<[String]>([])
        let observer = database.observe { transaction in
            let keys = transaction.ids.compactMap { try? JSONDecoder().decode(String.self, from: Data($0.id.utf8)) }
            let titles = keys.compactMap { try? database.fetch(Note.self, id: $0) }.map(\.title)
            seen.withLock { $0 += titles }
            // A write from a handler is delivered after the one being handled, never during it.
            if titles == ["A"] { try? database.transaction { $0.insert(Note(id: "2", title: "B")) } }
        }
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        database.waitForObservers()
        #expect(seen.withLock { $0 } == ["A", "B"])
        _ = observer
    }

    @Test func everyObserverHearsEveryTransaction() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let first = Recorder(), second = Recorder()
        let observers = [first.observe(database), second.observe(database)]
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        database.waitForObservers()
        #expect(first.all.count == 1)
        #expect(second.all.count == 1)
        _ = observers
    }

    @Test func aWriterNeverRunsHandlers() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let lock = Mutex(0)
        let observer = database.observe { _ in lock.withLock { $0 += 1 } }
        // Delivered on the writer, the handler would wait forever for the lock the writer holds.
        try lock.withLock { _ in try database.transaction { $0.insert(Note(id: "1", title: "A")) } }
        database.waitForObservers()
        #expect(lock.withLock { $0 } == 1)
        _ = observer
    }

    @Test @MainActor func anotherConnectionsCommitIsHeardAsTheAppBecomesActive() throws {
        let file: URL = URL.temporaryDirectory.appending(components: UUID().uuidString, "Notes.sqlite")
        let database = try LocalDatabase(for: [Note.self], file: file)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let context = LocalDatabase.Context(database)
        let first = try context.observe(Note.self, id: "1", zone: nil).stamp
        let heard = Mutex<[Set<LocalDatabase.Snapshot.ID>]>([])
        let observer = database.observe { transaction in heard.withLock { $0.append(transaction.ids) } }
        context.followOtherConnections()
        database.waitForObservers()
        #expect(heard.withLock { $0 }.isEmpty, "Nothing else committed.")

        // An app extension's database on the same file.
        let other = try LocalDatabase(for: [Note.self], file: file)
        try other.transaction { batch in
            batch.insert(Note(id: "2", title: "B"))
            batch.delete(Note.self, id: "1")
        }
        #expect(context.isCurrent(first, observing: false), "Nothing in this process said so.")
        context.followOtherConnections()
        database.waitForObservers()
        #expect(heard.withLock { $0 } == [[LocalDatabase.Snapshot.ID(type: "Note", id: "2", zone: .default)]],
                "Every stored value, once, whichever context asks first.")
        #expect(!context.isCurrent(first, observing: false), "What the context read, the deleted value too, reads again.")
        let second = try context.observe(Note.self, id: "1", zone: nil).stamp
        context.followOtherConnections()
        #expect(context.isCurrent(second, observing: false), "Once.")
        _ = observer
    }
}
