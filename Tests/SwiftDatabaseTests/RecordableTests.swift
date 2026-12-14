// `Recordable` is a SwiftUI property wrapper, so it is checked in the macOS job.
#if canImport(SwiftUI)
@testable import SwiftDatabase
import SwiftUI
import Testing

/// `@Recordable`: one value by its id in the environment's zone, read live and written through its value or its `$`.
@MainActor
struct RecordableTests {
    func context() throws -> LocalDatabase.Context {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        context.insert(Note(id: "a", title: "A"))
        try context.save()
        return context
    }

    /// What a view's body saw, and how to write its value afterwards.
    final class Seen {
        var titles: [String?] = []
        var binding: Binding<Note?>?
        var assign: ((Note?) -> Void)?
    }

    struct NoteEditor: View {
        @Recordable var note: Note?
        let seen: Seen

        var body: some View {
            let _ = seen.titles.append(note?.title)
            let _ = seen.binding = $note
            let _ = seen.assign = { note = $0 }
            Text(note?.title ?? "None")
        }
    }

    func render(_ id: Note.ID, in context: LocalDatabase.Context?, zone: Zone = .default) -> Seen {
        render(Recordable(Note.self, id: id), in: context, zone: zone)
    }

    func render(_ note: Recordable<Note>, in context: LocalDatabase.Context?, zone: Zone = .default) -> Seen {
        let seen = Seen()
        let editor = NoteEditor(note: note, seen: seen)
        if let context {
            _ = ImageRenderer(content: editor.databaseContext(context).databaseZone(zone)).cgImage
        } else {
            _ = ImageRenderer(content: editor).cgImage
        }
        return seen
    }

    @Test func itReadsTheValueLive() throws {
        let context = try context()
        #expect(render("a", in: context).titles.last == "A")
        #expect(render("z", in: context).titles.last == .some(nil), "None with that id.")
        #expect(render("a", in: nil).titles.last == .some(nil), "None without a context.")
    }

    @Test func settingTheValueDraftsAnEdit() throws {
        let context = try context()
        let seen = render("a", in: context)
        seen.assign?(Note(id: "a", title: "Edited"))
        #expect(try context.fetch(Note.self, id: "a")?.title == "Edited")
        seen.binding?.wrappedValue = Note(id: "a", title: "Bound")
        #expect(try context.fetch(Note.self, id: "a")?.title == "Bound", "$ does the same.")
        #expect(context.hasChanges, "A draft, until the context saves.")
    }

    @Test func anotherValueIsDraftedAsItIs() throws {
        let context = try context()
        render("a", in: context).assign?(Note(id: "b", title: "B"))
        #expect(try context.fetch(Note.self, id: "b")?.title == "B")
        #expect(try context.fetch(Note.self, id: "a")?.title == "A", "The first stays.")
    }

    @Test func nilDeletesTheValueShownAsADraft() throws {
        let context = try context()
        render("a", in: context).assign?(nil)
        #expect(try context.fetch(Note.self, id: "a") == nil)
        context.rollback()
        #expect(try context.fetch(Note.self, id: "a")?.title == "A", "Rollback brings it back.")
        render("a", in: context).binding?.wrappedValue = nil
        #expect(try context.fetch(Note.self, id: "a") == nil, "$ does the same.")
    }

    @Test func everythingIsInTheEnvironmentsZone() throws {
        let context = try context()
        context.insert(Note(id: "a", title: "Work A"), in: "Work")
        let seen = render("a", in: context, zone: "Work")
        #expect(seen.titles.last == "Work A")
        seen.assign?(Note(id: "a", title: "Work Edited"))
        #expect(try context.fetch(Note.self, id: "a", in: "Work")?.title == "Work Edited")
        #expect(try context.fetch(Note.self, id: "a")?.title == "A", "The default zone's is untouched.")
    }

    @Test func aNewValueIsShownAndInsertedOnlyOnceItChanges() throws {
        let context = try context()
        let seen = render(Recordable(Note(id: "new", title: "")), in: context)
        #expect(seen.titles.last == "", "Shown as handed, though the context has none.")
        #expect(seen.binding?.wrappedValue?.id == "new")

        seen.assign?(Note(id: "new", title: ""))
        seen.binding?.wrappedValue = Note(id: "new", title: "")
        #expect(try context.fetch(Note.self, id: "new") == nil, "Unchanged, so nothing is inserted.")
        #expect(!context.hasChanges)

        seen.binding?.wrappedValue = Note(id: "new", title: "Typed")
        #expect(try context.fetch(Note.self, id: "new")?.title == "Typed", "The first change inserts it.")
    }

    @Test func nilOnANewValueDeletesNothing() throws {
        let context = try context()
        render(Recordable(Note(id: "new", title: "")), in: context).assign?(nil)
        #expect(try context.fetch(Note.self, id: "new") == nil)
        #expect(try context.fetch(Note.self, id: "a") != nil)
    }

    @Test func aSavedValueHandedOverIsReadFromTheContext() throws {
        let context = try context()
        #expect(render(Recordable(Note(id: "a", title: "Stale")), in: context).titles.last == "A", "The context's value wins.")
    }

    @Test func withoutAContextNothingChanges() throws {
        render("a", in: nil).assign?(nil)   // a runtime warning
    }
}
#endif
