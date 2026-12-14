// `Record`, `Records` and `Referenced` are SwiftUI property wrappers, so the shapes a view declares are checked in the
// macOS job.
#if canImport(SwiftUI)
@testable import SwiftDatabase
import SwiftUI
import Testing

/// A child view that declares its wrappers without an `init`, so the memberwise one takes each wrapper, as a view
/// with `@Binding` takes a `Binding`.
@MainActor
private struct NoteHeader: View {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    @Record var note: Note?
    @Recordable var editable: Note?
    @Referenced var folder: Folder?
    @Referenced var tags: [Tag]

    var body: some View {
        List {
            ForEach($tags) { $tag in Text("\(tag.id)") }
                .onDelete { try? $tags.remove(atOffsets: $0) }
        }
        .onAppear {
            $tags.append(Tag(id: 9))
            $folder.wrappedValue = nil      // removes the reference
            $note.wrappedValue = nil        // changes nothing
            if let copy = editable { editable = copy }   // drafts the edit
            $editable.wrappedValue = nil    // deletes it
            _ = note?.id
        }
        .onDatabaseError { error in _ = error.localizedDescription }
        .databaseUndo()
    }
}

@MainActor
private struct NoteList: View {
    typealias Note = ReferenceTests.Note

    @Records(sortBy: [SortDescriptor(\.id)], batchSize: 20) var notes: [Note]
    @Record var byID: Note?

    init(id: Note.ID) { _byID = Record(Note.self, id: id, in: "Work") }

    var body: some View {
        List {
            ForEach($notes) { $note in
                NoteHeader(note: Record(note), editable: Recordable(note), folder: Referenced(note.folder), tags: Referenced(note.tags))
            }
            .onDelete { try? $notes.delete(atOffsets: $0) }
        }
    }
}

@MainActor
struct WrapperShapeTests {
    @Test func childViewsTakeEachWrapperThroughTheirMemberwiseInit() {
        _ = NoteList(id: "n1")
    }
}
#endif
