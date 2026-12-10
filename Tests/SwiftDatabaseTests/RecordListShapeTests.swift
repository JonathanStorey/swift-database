// `RecordList` and `Record` are SwiftUI property wrappers, so the shapes a view declares are checked in the macOS job.
#if canImport(SwiftUI)
@testable import SwiftDatabase
import SwiftUI
import Testing

/// A view declaring each shape `@RecordList` and `@Record` take, which only has to compile: a bare query infers
/// `Source == Never`, references name their source, and each `$` offers only what fits it.
@MainActor
private struct NoteShapes: View {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    @RecordList() var notes: [Note]   // a bare `@RecordList var` cannot infer `Source`
    @RecordList(sortBy: [SortDescriptor(\.id)], batchSize: 20) var sorted: [Note]
    @RecordList(in: "Work") var work: [Note]
    @RecordList<Tag, Note> var tags: [Tag]
    @Record var note: Note?
    @Record var folder: Folder?

    init(note: Note) {
        _tags = RecordList(note.tags, sortBy: [SortDescriptor(\.id)])
        _note = Record(note)
        _folder = Record(note.folder)
    }

    var body: some View {
        List {
            ForEach($notes) { $note in Text(note.id) }
                .onDelete { try? $notes.delete(atOffsets: $0) }
            ForEach($tags) { tag in Text("\(tag.id)") }
                .onDelete { try? $tags.remove(atOffsets: $0) }
        }
        .onAppear {
            $notes.loadMore()
            $notes.insert(Note(id: "new"))
            $tags.append(Tag(id: 9))
            _ = $notes.totalCount
            $note.wrappedValue = note
        }
    }
}

@MainActor
struct RecordListShapeTests {
    @Test func aViewDeclaringEachShapeCompiles() {
        _ = NoteShapes(note: ReferenceTests.Note(id: "n1"))
    }
}
#endif
