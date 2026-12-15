import Foundation
@testable import SwiftDatabase
import Testing

/// What `@Record` reads and changes through its context: one value by its id, observed even while missing.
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

// `Record` is a SwiftUI property wrapper, so the view's side is checked in the macOS job.
#if canImport(SwiftUI)
import SwiftUI

/// `@Record` in a view: the newest value with the handed value's id, written through its value or its `$`.
@MainActor
struct RecordViewTests {
    func context() throws -> LocalDatabase.Context {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        context.insert(Note(id: "a", title: "A"))
        try context.save()
        return context
    }

    /// What a view's body saw, and how to write its value afterwards.
    final class Seen {
        var titles: [String] = []
        var binding: Binding<Note>?
        var assign: ((Note) -> Void)?
    }

    struct NoteEditor: View {
        @Record var note: Note
        let seen: Seen

        var body: some View {
            let _ = seen.titles.append(note.title)
            let _ = seen.binding = $note
            let _ = seen.assign = { note = $0 }
            Text(note.title)
        }
    }

    struct WorkEditor: View {
        @Record var note: Note
        let seen: Seen

        init(note: Note, seen: Seen) {
            _note = Record(wrappedValue: note, in: "Work")
            self.seen = seen
        }

        var body: some View {
            let _ = seen.titles.append(note.title)
            let _ = seen.assign = { note = $0 }
            Text(note.title)
        }
    }

    func render(_ view: some View, in context: LocalDatabase.Context?, zone: Zone = .default) {
        if let context {
            _ = ImageRenderer(content: view.databaseContext(context).databaseZone(zone)).cgImage
        } else {
            _ = ImageRenderer(content: view).cgImage
        }
    }

    func render(_ note: Note, in context: LocalDatabase.Context?, zone: Zone = .default) -> Seen {
        let seen = Seen()
        render(NoteEditor(note: note, seen: seen), in: context, zone: zone)
        return seen
    }

    @Test func aStaleValueHandedOverShowsTheContextsNewest() throws {
        let context = try context()
        #expect(render(Note(id: "a", title: "Stale"), in: context).titles.last == "A", "The context's value wins.")
        context.insert(Note(id: "a", title: "Drafted"))
        #expect(render(Note(id: "a", title: "Stale"), in: context).titles.last == "Drafted", "Drafts included.")
    }

    @Test func settingTheValueDraftsAnEdit() throws {
        let context = try context()
        let seen = render(Note(id: "a", title: "A"), in: context)
        seen.assign?(Note(id: "a", title: "Edited"))
        #expect(try context.fetch(Note.self, id: "a")?.title == "Edited")
        seen.binding?.wrappedValue.title = "Bound"
        #expect(try context.fetch(Note.self, id: "a")?.title == "Bound", "$ does the same.")
        #expect(context.hasChanges, "A draft, until the context saves.")
    }

    @Test func aNewValueIsShownAndInsertedOnlyOnceItChanges() throws {
        let context = try context()
        let seen = render(Note(id: "new", title: ""), in: context)
        #expect(seen.titles.last == "", "Shown as handed, though the context has none.")
        #expect(seen.binding?.wrappedValue.id == "new")

        seen.assign?(Note(id: "new", title: ""))
        seen.binding?.wrappedValue = Note(id: "new", title: "")
        #expect(try context.fetch(Note.self, id: "new") == nil, "Unchanged, so nothing is inserted.")
        #expect(!context.hasChanges)

        seen.binding?.wrappedValue.title = "Typed"
        #expect(try context.fetch(Note.self, id: "new")?.title == "Typed", "The first change inserts it.")
    }

    @Test func aValueDeletedElsewhereShowsTheHandedValueUntilItChanges() throws {
        let context = try context()
        let seen = render(Note(id: "a", title: "Handed"), in: context)
        _ = try context.delete(Note.self, id: "a")
        #expect(seen.binding?.wrappedValue.title == "Handed", "Nothing with its id, so the handed value shows.")
        #expect(try context.fetch(Note.self, id: "a") == nil, "Reading never inserts.")
        seen.binding?.wrappedValue.title = "Again"
        #expect(try context.fetch(Note.self, id: "a")?.title == "Again", "A change inserts it again.")
    }

    @Test func anotherIdIsRefused() throws {
        let context = try context()
        render(Note(id: "a", title: "A"), in: context).assign?(Note(id: "b", title: "B"))   // a runtime warning
        #expect(try context.fetch(Note.self, id: "b") == nil)
        #expect(!context.hasChanges)
    }

    @Test func inNamesTheZoneOverTheEnvironments() throws {
        let context = try context()
        context.insert(Note(id: "a", title: "Work A"), in: "Work")
        #expect(render(Note(id: "a", title: ""), in: context, zone: "Work").titles.last == "Work A", "The environment's zone.")

        let seen = Seen()
        render(WorkEditor(note: Note(id: "a", title: ""), seen: seen), in: context)
        #expect(seen.titles.last == "Work A", "in: wins over the environment's default zone.")
        seen.assign?(Note(id: "a", title: "Work Edited"))
        #expect(try context.fetch(Note.self, id: "a", in: "Work")?.title == "Work Edited")
        #expect(try context.fetch(Note.self, id: "a")?.title == "A", "The default zone's is untouched.")
    }

    @Test func withoutAContextTheHandedValueShowsAndNothingChanges() throws {
        let seen = render(Note(id: "a", title: "Handed"), in: nil)
        #expect(seen.titles.last == "Handed")
        seen.assign?(Note(id: "a", title: "Edited"))   // a runtime warning
    }
}
#endif
