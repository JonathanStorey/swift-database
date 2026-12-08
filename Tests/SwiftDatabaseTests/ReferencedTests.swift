import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// What `@Referenced` reads and changes through its context: one property's targets, read afresh, drafts included, in
/// the zone its value was fetched from, and changed by difference.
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

    /// The ids of the tags `note` has as `context` has them now, read as `@Referenced` reads them.
    func tags(of note: Note, in context: LocalDatabase.Context) throws -> [Int] {
        try context.fetch(note.tags).map(\.id)
    }

    /// The id of the folder `note` is in as `context` has it now, read as `@Referenced` reads it.
    func folder(of note: Note, in context: LocalDatabase.Context) throws -> String? {
        try context.fetch(note.folder)?.id
    }

    /// The tags of `note` as `$tags` gives them, read and changed through `context`, as `@Referenced` makes them.
    func records(of note: Note, in context: LocalDatabase.Context?) throws -> ReferencedRecords<Tag> {
        ReferencedRecords(try context?.fetch(note.tags) ?? [], context: context, references: note.tags)
    }

    /// The ids of the tags of `note` after `move` on its records.
    func moving(_ offsets: IndexSet, to destination: Int) throws -> [Int] {
        let (context, note) = try context()
        try records(of: note, in: context).move(fromOffsets: offsets, toOffset: destination)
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
        #expect(try context.database.fetch(Note.self, id: "n1").map { Array($0.tags) } == [1, 2, 3], "Nothing is saved until the context saves.")
        try self.records(of: note, in: context).remove(atOffsets: [0, 2])
        #expect(try tags(of: note, in: context) == [3])
    }

    @Test func anAppendTheContextRefusesAddsNothing() throws {
        let (context, note) = try context()
        let refusing = ReferencedRecords<Tag>([], context: context, references: References(note, at: \Note.id))
        #expect(!refusing.append(Tag(id: 4)), "Note.id is no reference, so the context refuses it, which is logged.")
        #expect(try context.fetch(Tag.self, id: 4) == nil, "Nothing is drafted.")
    }

    @Test func aMoveAddsAgainFromTheFirstValueTheDifferenceInserts() throws {
        #expect(try moving([0], to: 3) == [2, 3, 1])
        #expect(try moving([2], to: 0) == [3, 1, 2])
        #expect(try moving([0, 2], to: 2) == [2, 1, 3], "Moved values keep their order, before the value at the destination.")
        #expect(try moving([1], to: 1) == [1, 2, 3])
        #expect(try moving([1], to: 2) == [1, 2, 3], "Just after itself is where it was.")
        let (context, note) = try context()
        try records(of: note, in: context).move(fromOffsets: [2], toOffset: 2)
        #expect(!context.hasChanges, "A move that changes nothing writes nothing.")
        try records(of: note, in: context).move(fromOffsets: [0], toOffset: 3)
        let drafted: Int = context.drafts.keys.filter { $0.type == "Reference" }.count
        #expect(drafted == 1, "Moving 1 last adds only 1 again: 2 and 3 keep their references.")
    }

    @Test func withoutAContextAListShowsAndChangesNothing() throws {
        let records = try records(of: Note(id: "n1"), in: nil)
        #expect(records.isEmpty)
        #expect(!records.append(Tag(id: 1)))
        try records.remove(Tag(id: 1))
        try records.move(fromOffsets: [], toOffset: 0)
    }

    @Test func aListReadsEveryTargetInTheOrderItWasAdded() throws {
        let (context, note) = try context()
        #expect(try tags(of: note, in: context) == [1, 2, 3])
        try context.insert(Tag(id: 4), into: note, at: \.tags)
        try context.remove(Tag(id: 2), from: note, at: \.tags)
        #expect(Array(note.tags) == [1, 2, 3], "The value given keeps what it was fetched with.")
        #expect(try tags(of: note, in: context) == [1, 3, 4], "The references are read afresh, drafts included.")
        _ = try context.delete(Tag.self, id: 3)
        #expect(try tags(of: note, in: context) == [1, 4], "A deleted target is left out.")
        try context.insert(Tag(id: 1), into: note, at: \.tags)
        #expect(try tags(of: note, in: context) == [1, 4], "A target already there keeps its place.")
    }

    @Test func addingAgainPutsATargetLast() throws {
        let (context, note) = try context()
        for id in [1, 2] { try context.remove(Tag(id: id), from: note, at: \.tags) }
        for id in [2, 1] { try context.insert(Tag(id: id), into: note, at: \.tags) }
        #expect(try tags(of: note, in: context) == [3, 2, 1])
        try context.save()
        #expect(try tags(of: note, in: context) == [3, 2, 1], "The new order is saved.")
    }

    @Test func oneIsSetReplacedAndClearedByItsDifference() throws {
        let (context, note) = try context()
        let reference: References<Folder> = note.folder.references
        #expect(try folder(of: note, in: context) == "f1")
        let f1: Folder? = Folder(id: "f1")
        let f2: Folder? = Folder(id: "f2")
        try context.apply(f2.difference(from: f1) { $0.id == $1.id }, to: reference)
        #expect(try folder(of: note, in: context) == "f2", "The new folder replaces the old.")
        #expect(try context.fetch(Folder(id: "f1").notes).isEmpty, "Either side reads the same references.")
        try context.apply(Folder?.none.difference(from: f2) { $0.id == $1.id }, to: reference)
        #expect(try folder(of: note, in: context) == nil)
        try context.apply(f1.difference(from: nil) { $0.id == $1.id }, to: reference)
        #expect(try folder(of: note, in: context) == "f1")
    }

    @Test func aReferenceBringsBackASourceThatWasDeleted() throws {
        let (context, note) = try context()
        _ = try context.delete(Note.self, id: "n1")
        try context.save()
        #expect(try context.fetch(Note.self, id: "n1") == nil)
        #expect(try records(of: note, in: context).append(Tag(id: 4)))
        #expect(try context.fetch(Note.self, id: "n1") != nil, "The note comes back as the view was given it.")
        #expect(try tags(of: note, in: context) == [4], "Its old references went with it.")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "n1").map { Array($0.tags) } == [4])
    }

    @Test func aFetchedValueKeepsItsZoneEvenWithoutReferences() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil))
        context.zone = "work"
        try context.insert(Tag(id: 9), into: Note(id: "w1"), at: \.tags)
        try context.save()
        let note = try #require(try context.fetch(Note.self, id: "w1"))
        context.zone = nil
        let zone: JSONRepresentation? = note.folder.references.zone
        #expect(zone != nil, "A @Reference holding nothing still knows its zone.")
        #expect(note.tags.zone == zone)
        #expect(try tags(of: Note(id: "w1"), in: context) == [], "A note made in code is in the context's own zone, which has no such note.")
        #expect(try tags(of: note, in: context) == [9])
        try context.insert(Tag(id: 10), into: note, at: \.tags)
        #expect(try tags(of: note, in: context) == [9, 10])
        #expect(try context.fetch(Tag.self, id: 10) == nil, "Written to the value's zone, whatever the context's.")
        try context.insert(Folder(id: "f1"), into: note, at: \.folder)
        #expect(try folder(of: note, in: context) == "f1")
        context.zone = "work"
        #expect(try context.fetch(Tag.self, id: 10) != nil)
        #expect(try context.fetch(Folder.self, id: "f1") != nil)
    }

    @Test func aValueMadeInCodeUsesTheContextsZoneAndIsInserted() throws {
        let (context, _) = try context()
        let note = Note(id: "new")
        #expect(note.tags.zone == nil)
        #expect(note.tags.source != nil, "Its property still names it, so its references read and change on their own.")
        #expect(try records(of: note, in: context).append(Tag(id: 1)))
        #expect(try context.fetch(Note.self, id: "new") != nil, "The note's draft comes with its first reference.")
        #expect(try tags(of: note, in: context) == [1])
    }

    @Test func onlyAPropertyPointingAtTheTargetIsRead() throws {
        let (context, note) = try context()
        #expect(throws: DatabaseError.self) { try context.fetch(References<Tag>(note, at: \Note.id)) }
        #expect(throws: DatabaseError.self) { try context.fetch(References<Folder>(note, at: \Note.tags)) }
        #expect(try context.fetch(nil as Reference<Folder>) == nil, "nil points at nothing.")
        #expect(throws: DatabaseError.self) {
            try context.apply([Tag(id: 4)].difference(from: []) { $0.id == $1.id }, to: References(note, at: \Note.id))
        }
    }

    @Test func aReferenceReadsAfreshOnItsOwn() throws {
        let (context, _) = try context()
        let folder: Reference<Folder> = Note(id: "n1").folder
        #expect(folder == nil, "A note made in code holds no reference.")
        #expect(try context.fetch(folder)?.id == "f1", "It reads the reference of the note with its id.")
        try context.insert(Folder(id: "f2"), into: Note(id: "n1"), at: \.folder)
        #expect(try context.fetch(folder)?.id == "f2", "Read afresh each time, drafts included.")
    }

    @Test func aPropertysReferencesReadAfreshOnTheirOwn() throws {
        let (context, _) = try context()
        let tags: References<Tag> = Note(id: "n1").tags
        #expect(tags.isEmpty, "A note made in code holds no references.")
        #expect(try context.fetch(tags).map(\.id) == [1, 2, 3], "It reads the references of the note with its id.")
        try context.insert(Tag(id: 4), into: Note(id: "n1"), at: \.tags)
        #expect(try context.fetch(tags).map(\.id) == [1, 2, 3, 4], "Read afresh each time, drafts included.")
        #expect(tags == Note(id: "n1").tags, "The copy of the note it carries is left out of equality.")
    }
}
