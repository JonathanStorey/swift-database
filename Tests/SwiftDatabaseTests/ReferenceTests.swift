import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// `@Relationship` properties and their references, which read links and leave the JSON as it is.
struct ReferenceTests {
    // Like SwiftData, only one side names the inverse: naming it on both makes each macro wait on the other. A
    // property that is its own inverse says so with `isSymmetric` instead.
    struct Folder: Codable, Identifiable {
        var id: String
        @Relationship var notes: [Reference<Note>]
        init(id: String) { self.id = id }
    }

    struct Tag: Codable, Identifiable {
        var id: Int
        @Relationship var notes: [Reference<Note>]
        init(id: Int) { self.id = id }
    }

    struct Note: Codable, Hashable, Identifiable {
        var id: String
        @Relationship(inverse: \Folder.notes) var folder: Reference<Folder>?
        @Relationship(deleteRule: .cascade, inverse: \Tag.notes) var tags: [Reference<Tag>]
        @Relationship var related: [Reference<Note>]
        init(id: String) { self.id = id }
    }

    struct Person: Codable, Identifiable {
        var id: String
        @Relationship(isSymmetric: true) var friends: [Reference<Person>]
        @Relationship(isSymmetric: true) var spouse: Reference<Person>?
        @Relationship(inverse: \Person.mentees) var mentor: Reference<Person>?
        @Relationship var mentees: [Reference<Person>]
        init(id: String) { self.id = id }
    }

    let holder = AnyReference.Path(type: "Note", path: "tags", id: .string("n1"))

    /// A reference from the holder to the tag `id`, linked at `timestamp`, to the tag's property `path`.
    func tag(_ id: Int, at timestamp: Timestamp = Timestamp(), path: String? = "notes") throws -> Reference<Tag> {
        let target = AnyReference.Path(type: "Tag", path: path, id: .number(String(id)))
        let reference = AnyReference(holder, target, relationship: path == nil ? .toMany : .manyToMany, timestamp: timestamp)
        return try Reference(reference, holder: holder)
    }

    /// The timestamp `second` seconds past 1970.
    func second(_ second: Int) throws -> Timestamp {
        try Timestamp(Date(timeIntervalSince1970: TimeInterval(second)))
    }

    @Test func theyStartEmpty() {
        let note = Note(id: "n1")
        #expect(note.folder == nil)
        #expect(note.tags.isEmpty)
        #expect(note.related.isEmpty)
    }

    @Test func theJSONLeavesThemOut() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(Note(id: "n1")), as: UTF8.self) == #"{"id":"n1"}"#)

        let text = #"{"id":"n1","_folder":{"id":"f1"},"_tags":[1,2],"tags":[3]}"#
        let decoded = try JSONDecoder().decode(Note.self, from: Data(text.utf8))
        #expect(decoded.folder == nil, "Only the database fills a relationship.")
        #expect(decoded.tags.isEmpty)
    }

    @Test func theSchemaRecordsEachRelationship() throws {
        let note: String = try JSONSchema(for: Note.self).description
        for expected in [
            #""_folder":{"x-inverse":"notes","x-reference":"Folder"}"#,
            #""_tags":{"x-delete-rule":"cascade","x-inverse":"notes","x-references":"Tag"}"#,
            #""_related":{"x-references":"Note"}"#,
            #""required":["id"]"#,
        ] {
            #expect(note.contains(expected), "\(expected) in \(note)")
        }
        #expect(!note.contains("nullify"), "The default rule is left out: \(note)")
        #expect(try JSONSchema(for: Tag.self).description.contains(#""_notes":{"x-references":"Note"}"#), "The other side names nothing.")
    }

    @Test func aSymmetricRelationshipIsItsOwnInverse() throws {
        let person: String = try JSONSchema(for: Person.self).description
        for expected in [
            #""_friends":{"x-inverse":"friends","x-references":"Person"}"#,
            #""_spouse":{"x-inverse":"spouse","x-reference":"Person"}"#,
            #""_mentor":{"x-inverse":"mentees","x-reference":"Person"}"#,
            #""_mentees":{"x-references":"Person"}"#,
        ] {
            #expect(person.contains(expected), "\(expected) in \(person)")
        }
    }

    @Test func aHolderRoundTripsThroughTheDatabaseWithEmptyRelationships() throws {
        let database = try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil)
        try database.transaction { $0.insert(Note(id: "n1")) }
        let fetched = try #require(try database.fetch(Note.self, id: "n1"))
        #expect(fetched.folder == nil)
        #expect(fetched.tags.isEmpty)
    }

    @Test func aReferenceReadsItsTargetAndBothSides() throws {
        let reference = try tag(7)
        #expect(reference.id == 7)
        #expect(reference.from == "Note.tags")
        #expect(reference.to == "Tag.notes")
        #expect(reference.anyReference.id == AnyReference(holder, AnyReference.Path(type: "Tag", path: "notes", id: .number("7")), relationship: .manyToMany).id)
    }

    @Test func aTargetThatDeclaresNothingIsNamedByItsType() throws {
        #expect(try tag(7, path: nil).to == "Tag")
    }

    @Test func aSelfRelationshipPointsAtTheOtherNote() throws {
        let other = AnyReference.Path(type: "Note", path: "related", id: .string("n2"))
        let mine = AnyReference.Path(type: "Note", path: "related", id: .string("n1"))
        let reference = try Reference<Note>(AnyReference(other, mine, relationship: .manyToMany), holder: mine)
        #expect(reference.id == "n2")
        #expect(reference.from == "Note.related")
    }

    @Test func aReferenceThatCannotBeReadThrows() {
        let reference = AnyReference(holder, AnyReference.Path(type: "Tag", path: "notes", id: .string("not a number")), relationship: .manyToMany)
        #expect(throws: DecodingError.self, "The target's id is not a Tag.ID.") { try Reference<Tag>(reference, holder: holder) }
        let stranger = AnyReference.Path(type: "Note", path: "tags", id: .string("n9"))
        #expect(throws: DecodingError.self, "The holder is not a path.") { try Reference<Tag>(reference, holder: stranger) }
    }

    @Test func equalityIgnoresWhenTheyWereLinked() throws {
        #expect(try tag(7, at: second(1)) == tag(7, at: second(5)))
        #expect(try tag(7).hashValue == tag(7, at: second(5)).hashValue)
        #expect(try tag(7) != tag(8))
    }

    @Test func referencesSortInTheOrderTheyWereLinked() throws {
        let references = [try tag(3, at: second(4)), try tag(1, at: second(2)), try tag(2, at: second(1)), try tag(4, at: second(3))]
        #expect(references.sorted().map(\.id) == [2, 1, 4, 3])
    }

    @Test func linksWithOneTimestampSortByTheTargetsID() throws {
        let timestamp = Timestamp()
        #expect([try tag(3, at: timestamp), try tag(1, at: timestamp), try tag(2, at: timestamp)].sorted().map(\.id) == [1, 2, 3])
    }
}
