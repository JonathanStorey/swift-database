import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// What `@Referenced` reads and changes through its context: one property's targets, read afresh, drafts included, in
/// the zone its value was fetched from.
@MainActor
struct ReferencedTests {
    typealias Folder = ReferenceTests.Folder
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag

    /// A context whose database saved the note "n1" in the folder "f1", with the tags 1, 2 and 3 added in that order,
    /// and the note as it fetches it.
    func context() throws -> (LocalDatabase.Context, Note) {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil))
        try context.insert(Note(id: "n1"), into: Folder(id: "f1"), at: \.notes)
        for id in 1...3 { try context.insert(Tag(id: id), into: Note(id: "n1"), at: \.tags) }
        try context.save()
        return (context, try #require(try context.fetch(Note.self, id: "n1")))
    }

    /// The ids of the tags `note` has as `context` has them now, read as `@Referenced` reads them from `zone`.
    func tags(of note: Note, in context: LocalDatabase.Context, zone: JSONRepresentation? = nil) throws -> [Int] {
        try context.fetch(Tag.self, at: \Note.tags, of: note, zone: zone).map(\.id)
    }

    /// The tags of `note` as `$tags` gives them, read and changed through `context`, as `@Referenced` makes them.
    func records(of note: Note, in context: LocalDatabase.Context?) throws -> ReferencedRecords<Tag> {
        let tags: [Tag] = try context.map { try $0.fetch(Tag.self, at: \Note.tags, of: note, zone: nil) } ?? []
        return ReferencedRecords(tags, context: context) { context, tag, isAdded throws(DatabaseError) in
            guard isAdded else {
                try context.remove(tag, from: note, at: \Note.tags, zone: nil)
                return false
            }
            return try context.insert(tag, into: note, at: \Note.tags, zone: nil)
        }
    }

    /// The ids of the tags of `note` after `move` on its records.
    func moving(_ source: IndexSet, to destination: Int) throws -> [Int] {
        let (context, note) = try context()
        try records(of: note, in: context).move(fromOffsets: source, toOffset: destination)
        let moved: [Int] = try tags(of: note, in: context)
        try context.save()
        #expect(try tags(of: note, in: context) == moved, "The order is saved.")
        return moved
    }

    @Test func aListsRecordsChangeItsReferencesAsDrafts() throws {
        let (context, note) = try context()
        let records = try records(of: note, in: context)
        #expect(records.map(\.id) == [1, 2, 3])
        #expect(records.append(Tag(id: 4)))
        #expect(!records.append(Tag(id: 2)), "A tag already here stays where it is.")
        try records.remove(Tag(id: 1))
        #expect(try tags(of: note, in: context) == [2, 3, 4])
        #expect(try context.fetch(Tag.self, id: 4) != nil, "A new tag is inserted with its reference.")
        #expect(try context.database.fetch(Note.self, id: "n1")?.tags.map(\.id) == [1, 2, 3], "Nothing is saved until the context saves.")
        try self.records(of: note, in: context).remove(atOffsets: [0, 2])
        #expect(try tags(of: note, in: context) == [3])
    }

    @Test func anAppendTheContextRefusesAddsNothing() throws {
        let (context, note) = try context()
        let refusing = ReferencedRecords<Tag>([], context: context) { context, tag, _ throws(DatabaseError) in
            try context.insert(tag, into: note, at: \Note.id, zone: nil)
        }
        #expect(!refusing.append(Tag(id: 4)), "Note.id is no reference, so the context refuses it, which is logged.")
        #expect(try context.fetch(Tag.self, id: 4) == nil, "Nothing is drafted.")
    }

    @Test func aMoveAddsAgainFromTheFirstValueThatMoves() throws {
        #expect(try moving([0], to: 3) == [2, 3, 1])
        #expect(try moving([2], to: 0) == [3, 1, 2])
        #expect(try moving([0, 2], to: 2) == [2, 1, 3], "Moved values keep their order, before the value at the destination.")
        #expect(try moving([1], to: 1) == [1, 2, 3])
        #expect(try moving([1], to: 2) == [1, 2, 3], "Just after itself is where it was.")
        let (context, note) = try context()
        try records(of: note, in: context).move(fromOffsets: [2], toOffset: 2)
        #expect(!context.hasChanges, "A move that changes nothing writes nothing.")
        try records(of: note, in: context).move(fromOffsets: [2], toOffset: 1)
        let drafted: Int = context.drafts.keys.filter { $0.type == "Reference" }.count
        #expect(drafted == 2, "Only the values from the first that moves are added again: 3 and 2.")
    }

    @Test func withoutAContextAListShowsAndChangesNothing() throws {
        let records = try records(of: Note(id: "n1"), in: nil)
        #expect(records.isEmpty)
        #expect(!records.append(Tag(id: 1)))
        try records.move(fromOffsets: [0], toOffset: 0)
    }

    @Test func aListReadsEveryTargetInTheOrderItWasAdded() throws {
        let (context, note) = try context()
        #expect(try tags(of: note, in: context) == [1, 2, 3])
        try context.insert(Tag(id: 4), into: note, at: \.tags)
        try context.remove(Tag(id: 2), from: note, at: \.tags)
        #expect(note.tags.map(\.id) == [1, 2, 3], "The value given keeps what it was fetched with.")
        #expect(try tags(of: note, in: context) == [1, 3, 4], "The references are read afresh, drafts included.")
        _ = try context.delete(Tag.self, id: 3)
        #expect(try tags(of: note, in: context) == [1, 4], "A deleted target is left out.")
        try context.insert(Tag(id: 1), into: note, at: \.tags)
        #expect(try tags(of: note, in: context) == [1, 4], "A target already there keeps its place.")
    }

    @Test func addingAgainPutsATargetLast() throws {
        let (context, note) = try context()
        // As `move` reorders: every target from the first that moves is removed, then added again in its new order.
        for id in [1, 2] { try context.remove(Tag(id: id), from: note, at: \.tags) }
        for id in [2, 1] { try context.insert(Tag(id: id), into: note, at: \.tags) }
        #expect(try tags(of: note, in: context) == [3, 2, 1])
        try context.save()
        #expect(try tags(of: note, in: context) == [3, 2, 1], "The new order is saved.")
    }

    @Test func oneReadsWhatItPointsAt() throws {
        let (context, note) = try context()
        #expect(try context.fetch(Folder.self, at: \Note.folder, of: note, zone: nil).map(\.id) == ["f1"])
        try context.insert(Folder(id: "f2"), into: note, at: \.folder)
        #expect(try context.fetch(Folder.self, at: \Note.folder, of: note, zone: nil).map(\.id) == ["f2"], "Inserting replaces it.")
        try context.remove(Folder(id: "f2"), from: note, at: \.folder)
        #expect(try context.fetch(Folder.self, at: \Note.folder, of: note, zone: nil).isEmpty)
        #expect(try context.fetch(Note.self, at: \Folder.notes, of: Folder(id: "f1"), zone: nil).isEmpty, "Either side reads the same references.")
    }

    @Test func aFetchedValueKeepsItsZoneEvenWithoutReferences() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil))
        context.zone = "work"
        try context.insert(Tag(id: 9), into: Note(id: "w1"), at: \.tags)
        try context.save()
        let note = try #require(try context.fetch(Note.self, id: "w1"))
        context.zone = nil
        #expect(References<Tag>(of: note, at: "tags") == note.tags)
        let zone: JSONRepresentation? = try #require(References<Folder>(of: note, at: "folder")).zone
        #expect(zone != nil, "A @Reference holding nothing still knows its zone.")
        #expect(try tags(of: note, in: context) == [], "The context's own zone has no such note.")
        #expect(try tags(of: note, in: context, zone: zone) == [9])
        try context.insert(Tag(id: 10), into: note, at: \Note.tags, zone: zone)
        #expect(try tags(of: note, in: context, zone: zone) == [9, 10])
        #expect(try context.fetch(Tag.self, id: 10) == nil, "Written to the value's zone, whatever the context's.")
        try context.insert(Folder(id: "f1"), into: note, at: \Note.folder, zone: zone)
        #expect(try context.fetch(Folder.self, at: \Note.folder, of: note, zone: zone).map(\.id) == ["f1"])
        context.zone = "work"
        #expect(try context.fetch(Tag.self, id: 10) != nil)
        #expect(try context.fetch(Folder.self, id: "f1") != nil)
    }

    @Test func aValueMadeInCodeUsesTheContextsZoneAndIsInserted() throws {
        let (context, _) = try context()
        let note = Note(id: "new")
        #expect(References<Tag>(of: note, at: "tags")?.zone == nil)
        try context.insert(Tag(id: 1), into: note, at: \Note.tags, zone: nil)
        #expect(try context.fetch(Note.self, id: "new") != nil, "The note's draft comes with its first reference.")
        #expect(try tags(of: note, in: context) == [1])
    }

    @Test func onlyAReferenceToItsTargetIsFound() throws {
        let (context, note) = try context()
        #expect(References<Tag>(of: note, at: "tags") != nil)
        #expect(References<Tag>(of: note, at: "folder") == nil, "It points at Folder.")
        #expect(References<Tag>(of: note, at: "id") == nil)
        #expect(throws: DatabaseError.self) { try context.fetch(Tag.self, at: \Note.id, of: note, zone: nil) }
        #expect(throws: DatabaseError.self) { try context.fetch(Folder.self, at: \Note.tags, of: note, zone: nil) }
        #expect(throws: DatabaseError.self) { try context.insert(Tag(id: 4), into: note, at: \Note.id, zone: nil) }
    }
}
