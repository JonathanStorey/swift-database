import Foundation
import Observation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// Values drafted in a context, read before the database, and saved together.
@MainActor
struct ContextTests {
    typealias Card = EditMergeTests.Card

    func context(for types: [any Codable.Type] = [Note.self]) throws -> LocalDatabase.Context {
        try LocalDatabase.Context(try LocalDatabase(for: types, file: nil))
    }

    @Test func aDraftIsReadBeforeTheDatabase() throws {
        let context = try context()
        context.insert(Note(id: "1", title: "A"))
        #expect(try context.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try context.database.fetch(Note.self, id: "1") == nil, "Nothing is written before save.")
        #expect(context.hasChanges)
        try context.save()
        #expect(!context.hasChanges)
        #expect(try context.database.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try context.fetch(Note.self, id: "1") == Note(id: "1", title: "A"), "Read from the database once saved.")
    }

    @Test func insertingAgainReplacesTheDraft() throws {
        let context = try context()
        context.insert(Note(id: "1", title: "A"))
        context.insert(Note(id: "1", title: "B"))
        #expect(try context.fetch(Note.self, id: "1")?.title == "B")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1")?.title == "B")
    }

    @Test func deleteReturnsTheValueAndHidesIt() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "1", title: "A")) }
        #expect(try context.delete(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try context.fetch(Note.self, id: "1") == nil)
        #expect(try context.database.fetch(Note.self, id: "1") != nil, "Nothing is written before save.")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1") == nil)
    }

    @Test func deletingWhatIsNotThereChangesNothing() throws {
        let context = try context()
        #expect(try context.delete(Note.self, id: "1") == nil)
        #expect(!context.hasChanges)
        context.insert(Note(id: "2", title: "New"))
        #expect(try context.delete(Note(id: "2", title: "New")) == Note(id: "2", title: "New"))
        #expect(!context.hasChanges, "A value inserted and deleted before saving was never there.")
    }

    @Test func aValueThisTypeCannotReadCanStillBeDeleted() throws {
        let context = try context()
        let id = LocalDatabase.Row.ID(type: "Note", id: "1", zone: nil)
        try context.database.execute(#"INSERT INTO "values" (id, value) VALUES (?, ?)"#, [id.text, #"{"id":"1","title":5}"#])
        #expect(try context.delete(Note.self, id: "1") == nil, "Unreadable, so nothing to return.")
        #expect(context.hasChanges)
        try context.save()
        #expect(try context.database.ids().isEmpty)
    }

    @Test func eachZoneHasItsOwnDrafts() throws {
        let context = try context()
        context.insert(Note(id: "1", title: "Home"))
        context.insert(Note(id: "1", title: "Work"), in: "work")
        #expect(try context.fetch(Note.self, id: "1")?.title == "Home")
        #expect(try context.fetch(Note.self, id: "1", in: "work")?.title == "Work")
        try context.delete(Note.self, id: "1", in: "work")
        #expect(try context.fetch(Note.self, id: "1")?.title == "Home")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1")?.title == "Home")
        #expect(try context.database.fetch(Note.self, id: "1", in: "work") == nil)
    }

    @Test func aSaveIsOneTransactionByTheApp() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "old", title: "Old")) }
        context.database.waitForObservers()
        let transactions = Mutex<[LocalDatabase.Transaction]>([])
        let observer = context.database.observe { transaction in transactions.withLock { $0.append(transaction) } }
        context.insert(Note(id: "1", title: "A"))
        context.insert(Note(id: "2", title: "B"))
        try context.delete(Note.self, id: "old")
        try context.save()
        context.database.waitForObservers()
        let saved = transactions.withLock { $0 }
        #expect(saved.count == 1)
        #expect(saved.first?.author == nil)
        #expect(saved.first?.ids.count == 3)
        withExtendedLifetime(observer) {}
    }

    @Test func nothingChangedWritesNothing() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "1", title: "A")) }
        context.database.waitForObservers()
        let transactions = Mutex(0)
        let observer = context.database.observe { _ in transactions.withLock { $0 += 1 } }
        try context.save()
        context.insert(Note(id: "1", title: "A"))
        #expect(!context.hasChanges, "A value inserted as it was saved is no change.")
        try context.save()
        context.database.waitForObservers()
        let count: Int = transactions.withLock { $0 }
        #expect(count == 0)
        withExtendedLifetime(observer) {}
    }

    @Test func aFailedSaveKeepsEveryDraft() throws {
        let context = try context()
        try context.database.execute(#"CREATE TEMP TRIGGER refuse BEFORE INSERT ON "values" BEGIN SELECT RAISE(ABORT, 'refused'); END"#)
        context.insert(Note(id: "1", title: "A"))
        context.insert(Note(id: "2", title: "B"))
        #expect(throws: DatabaseError.self) { try context.save() }
        #expect(try context.database.ids().isEmpty, "All or nothing.")
        #expect(context.hasChanges)
        #expect(try context.fetch(Note.self, id: "2")?.title == "B")
        try context.database.execute("DROP TRIGGER refuse")
        try context.save()
        #expect(try context.database.ids().count == 2)
    }

    @Test func rollbackDiscardsEveryDraft() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "1", title: "A")) }
        context.insert(Note(id: "1", title: "Edited"))
        context.insert(Note(id: "2", title: "New"))
        context.rollback()
        #expect(!context.hasChanges)
        #expect(try context.fetch(Note.self, id: "1")?.title == "A")
        #expect(try context.fetch(Note.self, id: "2") == nil)
    }

    @Test func aSaveKeepsAChangeSavedSinceTheDraftOpened() throws {
        let context = try context(for: [Card.self])
        try context.database.transaction { $0.insert(Card(id: "c1", title: "A", body: "B")) }
        context.insert(Card(id: "c1", title: "Ours", body: "B"))
        try context.database.transaction { $0.insert(Card(id: "c1", title: "A", body: "Theirs")) }
        try context.save()
        #expect(try context.database.fetch(Card.self, id: "c1") == Card(id: "c1", title: "Ours", body: "Theirs"))
    }

    @Test func aDraftHasItsSavedRelationships() throws {
        let context = try LocalDatabase.Context(try LinkReadTests().database())
        let note = try #require(try context.fetch(LinkReadTests.Note.self, id: "n1"))
        #expect(note.tags.map(\.id) == [1, 2])
        context.insert(note)
        #expect(try context.fetch(LinkReadTests.Note.self, id: "n1")?.tags.map(\.id) == [1, 2], "Read from the draft.")
        #expect(try context.fetch(LinkReadTests.Note.self, id: "n1")?.folder?.id == "f1")
        context.insert(LinkReadTests.Note(id: "n3"))
        #expect(try context.fetch(LinkReadTests.Note.self, id: "n3")?.tags.isEmpty == true)
    }

    @Test func aDraftIsObserved() throws {
        let context = try context()
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.fetch(Note.self, id: "1")
        } onChange: {
            changed.withLock { $0 = true }
        }
        context.insert(Note(id: "1", title: "A"))
        let didChange: Bool = changed.withLock { $0 }
        #expect(didChange)
    }
}
