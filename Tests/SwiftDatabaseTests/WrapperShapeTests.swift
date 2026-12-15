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

    /// A child view handed a note for `@Record` through its own init, and the note's references as the note's own
    /// `$folder` and `$tags`.
    @MainActor
    struct NoteHeader: View {
        @Record var note: Note
        @Reference var folder: Folder?
        @References var tags: [Tag]

        init(note: Note) {
            _note = Record(wrappedValue: note)
            _folder = note.$folder
            _tags = note.$tags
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
                note = note                     // unchanged, so nothing is drafted
                $note.wrappedValue.id = "other" // refused: another id
                _ = note.id
            }
            .onDatabaseError { error in _ = error.localizedDescription }
            .databaseUndo()
        }
    }

    /// A child view taking `@Record` through its memberwise init, which takes a plain `Note`, in a zone `in:` names.
    @MainActor
    struct NoteTitle: View {
        @Record(in: "Work") var note: Note

        var body: some View {
            TextField("Id", text: $note.id)
        }
    }

    @MainActor
    struct NoteList: View {
        @Records(sortBy: [SortDescriptor(\.id)], batchSize: 20) var notes: [Note]

        var body: some View {
            List {
                ForEach($notes) { $note in
                    NoteHeader(note: note)
                    NoteTitle(note: note)
                }
                .onDelete { try? $notes.delete(atOffsets: $0) }
            }
        }
    }
}

@MainActor
struct WrapperShapeTests {
    @Test func childViewsTakeEachWrapperThroughTheirMemberwiseInit() {
        _ = Shapes.NoteList()
    }
}
#endif
