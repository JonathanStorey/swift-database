import Foundation
@testable import SwiftDatabase
import Testing

/// What `@Record` reads and changes through its context: one value by its id, observed even while missing, or a
/// reference's target, changed by `replace(_:with:through:zone:)`.
@MainActor
struct RecordTests {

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
        try context.insert(Note(id: "a", title: "Edited"), zone: nil)
        #expect(try context.fetch(Note.self, id: "a")?.title == "Edited")
        #expect(context.hasChanges, "A draft, until the context saves.")
    }

    @Test func anotherValueIsDraftedAsItIsAndAnUnchangedOneIsNoChange() throws {
        let context = try context()
        try context.insert(Note(id: "b", title: "B"), zone: nil)
        #expect(!context.hasChanges, "B is saved as it is.")
        try context.insert(Note(id: "c", title: "New"), zone: "Work")
        #expect(try context.fetch(Note.self, id: "c", in: "Work")?.title == "New", "A new value is inserted in the record's zone.")
    }

}
