import Foundation
@testable import SwiftDatabase
import Testing

/// What `@Record` reads and changes through its context: one value by its id, observed even while missing, or a
/// reference's target, changed by `replace(_:with:through:zone:)`.
@MainActor
struct RecordTests {
    typealias Folder = ReferenceTests.Folder

    func context() throws -> LocalDatabase.Context {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        context.insert(Note(id: "a", title: "A"))
        context.insert(Note(id: "b", title: "B"))
        try context.save()
        return context
    }

    @Test func aMissingValueIsObservedUntilItIsInserted() throws {
        let context = try context()
        let missing: Observed<Note> = try context.observe(Note.self, id: "c", zone: nil)
        #expect(missing.values.isEmpty)
        #expect(context.isCurrent(missing.stamp, observing: false))
        context.insert(Note(id: "c", title: "C"))
        #expect(!context.isCurrent(missing.stamp, observing: false), "The view reads again once the value exists.")
        #expect(try context.observe(Note.self, id: "c", zone: nil).values.map(\.title) == ["C"])
    }

    @Test func aValueIsReadInItsZone() throws {
        let context = try context()
        context.insert(Note(id: "a", title: "Work A"), in: "Work")
        #expect(try context.observe(Note.self, id: "a", zone: "Work").values.map(\.title) == ["Work A"])
        #expect(try context.observe(Note.self, id: "a", zone: nil).values.map(\.title) == ["A"], "No zone is the default.")
    }

    @Test func anEditOfTheSameValueIsDrafted() throws {
        let context = try context()
        try context.replace(Note(id: "a", title: "A"), with: Note(id: "a", title: "Edited"), through: nil, zone: nil)
        #expect(try context.fetch(Note.self, id: "a")?.title == "Edited")
        #expect(context.hasChanges, "A draft, until the context saves.")
    }

    @Test func anotherValueIsDraftedAsItIsAndAnUnchangedOneIsNoChange() throws {
        let context = try context()
        try context.replace(Note(id: "a", title: "A"), with: Note(id: "b", title: "B"), through: nil, zone: nil)
        #expect(!context.hasChanges, "B is saved as it is.")
        try context.replace(Note(id: "a", title: "A"), with: Note(id: "c", title: "New"), through: nil, zone: "Work")
        #expect(try context.fetch(Note.self, id: "c", in: "Work")?.title == "New", "A new value is inserted in the record's zone.")
    }

    @Test func nilNeverDeletesAValueReadByID() throws {
        let context = try context()
        try context.replace(Note(id: "a", title: "A"), with: nil, through: nil, zone: nil)
        #expect(try context.fetch(Note.self, id: "a") != nil)
        #expect(!context.hasChanges)
    }

    @Test func aReferenceIsPointedElsewhereAndRemovedByNil() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [ReferenceTests.Note.self, Folder.self, ReferenceTests.Tag.self], file: nil))
        try context.insert(ReferenceTests.Note(id: "n1"), into: Folder(id: "f1"), at: \.notes)
        context.insert(Folder(id: "f2"))
        try context.save()
        let note: ReferenceTests.Note = try #require(try context.fetch(ReferenceTests.Note.self, id: "n1"))
        try context.replace(Folder(id: "f1"), with: Folder(id: "f2"), through: note.folder, zone: .default)
        #expect(try context.fetch(note.folder)?.id == "f2")
        try context.replace(Folder(id: "f2"), with: nil, through: note.folder, zone: .default)
        #expect(try context.fetch(note.folder) == nil, "The reference is removed.")
        #expect(try context.fetch(Folder.self, id: "f2") != nil, "Its target stays.")
    }

    @Test func referencesSortWithTheirStampsAndKeepTheirOrderOnTies() {
        let notes: [Note] = [Note(id: "1", title: "b"), Note(id: "2", title: "a"), Note(id: "3", title: "b")]
        let observed = Observed(values: notes, count: 3, stamp: [:], stamps: notes.map { [AnyHashable($0.id): 0] })
        let sorted: Observed<Note> = observed.sorted(by: [SortDescriptor(\.title)])
        #expect(sorted.values.map(\.id) == ["2", "1", "3"], "Ties keep the order the references were added.")
        #expect(sorted.stamps.map { $0.keys.first } == ["2", "1", "3"], "Each value keeps what it depends on.")
        #expect(observed.sorted(by: []).values.map(\.id) == ["1", "2", "3"])
    }
}
