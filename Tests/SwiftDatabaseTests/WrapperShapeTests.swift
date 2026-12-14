// `Record`, `Records`, `References` and `Reference` live in SwiftUI views, so the shapes a view declares are checked
// in the macOS job.
#if canImport(SwiftUI)
@testable import SwiftDatabase
import SwiftUI
import Testing

/// The shapes live in a namespace, so their names do not clash with the module's own test types.
private enum Shapes {
    struct Folder: Codable, Identifiable {
        var id: String
        @References var notes: [Note]
        init(id: String) { self.id = id }
    }

    struct Tag: Codable, Identifiable {
        var id: Int
    }

    struct Note: Codable, Identifiable {
        var id: String
        @Reference(from: \Folder.notes) var folder: Folder?
        @References var tags: [Tag]
        init(id: String) { self.id = id }
    }

    /// A child view handed `@Record` and `@Recordable` wrappers, as a view with `@Binding` is handed a `Binding`, and a
    /// note's references as the note's own `$folder` and `$tags`.
    @MainActor
    struct NoteHeader: View {
        @Record var note: Note?
        @Recordable var editable: Note?
        @Reference var folder: Folder?
        @References var tags: [Tag]

        init(note: Record<Note>, editable: Recordable<Note>, from value: Note) {
            _note = note
            _editable = editable
            _folder = value.$folder
            _tags = value.$tags
        }

        var body: some View {
            List {
                ForEach($tags) { $tag in Text("\(tag.id)") }
                ForEach(tags) { Text("\($0.id)") }
                    .onDelete { $tags.remove(atOffsets: $0) }
            }
            .onAppear {
                _ = $tags.insert(Tag(id: 9))
                _ = $folder.remove()            // removes the reference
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
    struct NoteList: View {
        @Records(sortBy: [SortDescriptor(\.id)], batchSize: 20) var notes: [Note]
        @Record var byID: Note?

        init(id: Note.ID) { _byID = Record(Note.self, id: id, in: "Work") }

        var body: some View {
            List {
                ForEach($notes) { $note in
                    NoteHeader(note: Record(note), editable: Recordable(note), from: note)
                }
                .onDelete { try? $notes.delete(atOffsets: $0) }
            }
        }
    }
}

@MainActor
struct WrapperShapeTests {
    @Test func childViewsTakeEachWrapperThroughTheirMemberwiseInit() {
        _ = Shapes.NoteList(id: "n1")
    }
}
#endif
