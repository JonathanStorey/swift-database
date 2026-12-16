#if canImport(Darwin)
import Foundation
@testable import SwiftDatabase
import Testing

/// A context recording its changes with an undo manager, each step one group, as one event would make it.
@MainActor
struct ContextUndoTests {
    typealias Card = EditMergeTests.Card
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    /// A context on a new database for `types`, recording with a manager that groups only when told.
    func context(for types: [any Codable.Type]) throws -> LocalDatabase.Context {
        let context = LocalDatabase.Context(try LocalDatabase(for: types, file: nil))
        let manager = UndoManager()
        manager.groupsByEvent = false
        context.undoManager = manager
        return context
    }

    /// Runs `change` as one undo group, as a button's action would.
    func step(_ context: LocalDatabase.Context, _ change: () throws -> Void) rethrows {
        context.undoManager?.beginUndoGrouping()
        defer { context.undoManager?.endUndoGrouping() }
        try change()
    }

    @Test func undoPutsBackAnEditAndRedoMakesItAgain() throws {
        let context = try context(for: [Card.self])
        step(context) { context.insert(Card(id: "c1", title: "A", body: "1")) }
        step(context) { context.insert(Card(id: "c1", title: "B", body: "1")) }
        context.undoManager?.undo()
        #expect(try context.fetch(Card.self, id: "c1")?.title == "A")
        context.undoManager?.undo()
        #expect(try context.fetch(Card.self, id: "c1") == nil, "Undoing an insert deletes it.")
        #expect(!context.hasChanges)
        context.undoManager?.redo()
        context.undoManager?.redo()
        #expect(try context.fetch(Card.self, id: "c1")?.title == "B")
    }

    @Test func oneUndoTakesBackAWholeCascade() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try step(context) {
            try context.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
            try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        }
        try context.save()
        try step(context) { try context.delete(Folder.self, id: "f1") }
        #expect(try context.fetch(Note.self, id: "n1") == nil)
        context.undoManager?.undo()
        #expect(try context.fetch(\Note.folder, of: "n1")?.id == "f1")
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [1])
        #expect(!context.hasChanges, "Back as it was saved.")
    }

    @Test func oneUndoBringsBackADeletedZone() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try step(context) {
            context.insert(Note(id: "n1"), in: "work")
            try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        }
        try context.save()
        try step(context) { try context.delete(zone: "work") }
        #expect(try context.fetch(Note.self, in: "work").isEmpty)
        context.undoManager?.undo()
        #expect(try context.fetch(\Note.tags, of: "n1", in: "work").map(\.id) == [1])
        #expect(!context.hasChanges)
    }

    @Test func undoAfterASaveKeepsWhatWasSavedSince() throws {
        let context = try context(for: [Card.self])
        try context.database.transaction { $0.insert(Card(id: "c1", title: "A", body: "1")) }
        step(context) { context.insert(Card(id: "c1", title: "Ours", body: "1")) }
        try context.save()
        try context.database.transaction { $0.insert(Card(id: "c1", title: "Ours", body: "Theirs")) }
        context.undoManager?.undo()
        #expect(try context.fetch(Card.self, id: "c1") == Card(id: "c1", title: "A", body: "Theirs"), "Only this context's change is taken back.")
        #expect(context.hasChanges, "Undo after a save is a change of its own.")
        try context.save()
        #expect(try context.database.fetch(Card.self, id: "c1") == Card(id: "c1", title: "A", body: "Theirs"))
    }

    struct Picture: Codable, Identifiable {
        var id: String
        @Asset var image: Data? = nil
    }

    @Test func undoingASavedDeletionFindsItsFileUntilTheContextForgetsItsUndo() throws {
        let context = try context(for: [Picture.self])
        let bytes = Data("picture".utf8)
        let file: URL = context.database.assets.appending(path: bytes.assetName)
        step(context) { context.insert(Picture(id: "p1", image: bytes)) }
        try context.save()
        try step(context) { try context.delete(Picture.self, id: "p1") }
        try context.save()
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)), "Undo can still bring it back.")
        context.undoManager?.undo()
        try context.save()
        #expect(try context.fetch(Picture.self, id: "p1")?.image == bytes)
        context.rollback()
        try context.database.transaction { $0.delete(Picture.self, id: "p1") }
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)), "Nothing can bring it back.")
    }

    @Test func rollbackForgetsWhatItCouldUndo() throws {
        let context = try context(for: [Card.self])
        step(context) { context.insert(Card(id: "c1", title: "A", body: "1")) }
        #expect(context.undoManager?.canUndo == true)
        context.rollback()
        #expect(context.undoManager?.canUndo == false)
    }

    @Test func eachWindowsManagerUndoesWhatWasDoneInItUntilTheContextIsReleased() throws {
        let first = UndoManager(), second = UndoManager()
        first.groupsByEvent = false
        second.groupsByEvent = false
        /// Runs `change` as one group in `manager`, as a button in its window would.
        func act(in manager: UndoManager, _ change: () -> Void) {
            manager.beginUndoGrouping()
            change()
            manager.endUndoGrouping()
        }
        do {
            let context = LocalDatabase.Context(try LocalDatabase(for: [Card.self], file: nil))
            try context.database.transaction { $0.insert(Card(id: "c1", title: "A", body: "1")) }
            context.undoManager = first
            act(in: first) { context.insert(Card(id: "c1", title: "B", body: "1")) }
            // The second window becomes key.
            context.undoManager = second
            act(in: second) { context.insert(Card(id: "c1", title: "B", body: "2")) }
            #expect(first.canUndo, "The first window still undoes what was done in it.")
            first.undo()
            #expect(try context.fetch(Card.self, id: "c1") == Card(id: "c1", title: "A", body: "2"), "Only its own change is taken back.")
            #expect(first.canRedo && !second.canRedo, "The redo goes back to the manager that undid.")
            first.redo()
            #expect(try context.fetch(Card.self, id: "c1")?.title == "B")
            context.undoManager = nil
            context.insert(Card(id: "c1", title: "C", body: "2"))
            #expect(second.canUndo, "Recording nowhere leaves what each manager holds.")
        }
        #expect(!first.canUndo && !second.canUndo, "A released context leaves nothing behind to undo in any window.")
    }

    @Test func aChangeThatChangesNothingIsNotRecorded() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Card.self], file: nil))
        // Grouping by event, a manager opens a group only when something is first recorded, and closes it as the run
        // loop turns, which it never does inside this test. A group opened by hand is kept even when empty.
        let manager = UndoManager()
        context.undoManager = manager
        try context.database.transaction { $0.insert(Card(id: "c1", title: "A", body: "1")) }
        context.insert(Card(id: "c1", title: "A", body: "1"))
        #expect(manager.groupingLevel == 0, "Nothing was recorded.")
        context.insert(Card(id: "c1", title: "B", body: "1"))
        #expect(manager.groupingLevel == 1, "A change is.")
    }
}
#endif
