import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// `@Relationship` properties and their references, which read links and leave the JSON as it is.
struct ReferenceTests {
    // Like SwiftData, only one side names the inverse: naming it on both makes each macro wait on the other.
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

    /// The tag references of a note, as its `tags` would read them.
    func tags(_ references: [Reference<Tag>]) -> [Reference<Tag>] {
        _RelationshipStorage<Note._Relationship_tags>(references).references
    }

    @Test func theyStartEmpty() {
        let note = Note(id: "n1")
        #expect(note.folder == nil)
        #expect(note.tags.isEmpty)
        #expect(note.related.isEmpty)
    }

    @Test func eachPropertyDescribesItsRelationship() {
        #expect(Note._Relationship_tags.name == "tags")
        #expect(Note._Relationship_tags.isMany)
        #expect(Note._Relationship_tags.inverse == "notes")
        #expect(Note._Relationship_tags.deleteRule == .cascade)
        #expect(Note._Relationship_tags.Target.self == Tag.self)
        #expect(!Note._Relationship_folder.isMany)
        #expect(Note._Relationship_folder.inverse == "notes")
        #expect(Note._Relationship_folder.deleteRule == .nullify)
        #expect(Note._Relationship_related.inverse == nil, "A property without an inverse is a one-sided pointer.")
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
        let text = try JSONSchema(for: Note.self).description
        for expected in [
            #""x-reference":"Folder""#, #""x-references":"Tag""#, #""x-references":"Note""#,
            #""x-inverse":"notes""#, #""x-delete-rule":"cascade""#, #""required":["id"]"#,
        ] {
            #expect(text.contains(expected), "\(expected) in \(text)")
        }
        #expect(!text.contains("nullify"), "The default rule is left out: \(text)")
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
        let references = tags([try tag(3, at: second(4)), try tag(1, at: second(2)), try tag(2, at: second(1)), try tag(4, at: second(3))])
        #expect(references.map(\.id) == [2, 1, 4, 3])
    }

    @Test func linksWithOneTimestampSortByTheTargetsID() throws {
        let timestamp = Timestamp()
        #expect(tags([try tag(3, at: timestamp), try tag(1, at: timestamp), try tag(2, at: timestamp)]).map(\.id) == [1, 2, 3])
    }
}

/// A `@Relationship` property's `$` value, which names what it points at.
struct DestinationTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    @Test func anEmptyPropertyKnowsOnlyItsType() {
        let note = Note(id: "n1")
        #expect(note.$tags.type == Tag.self)
        #expect(note.$tags.ids.isEmpty)
        #expect(note.$folder.type == Folder.self)
        #expect(note.$folder.ids.isEmpty)
    }

    @Test func itListsTheIDsInTheOrderTheyWereLinked() throws {
        let note = AnyReference.Path(type: "Note", path: "tags", id: .string("n1"))
        let references: [Reference<Tag>] = try [(8, 2), (7, 1)].map { id, second in
            let far = AnyReference.Path(type: "Tag", path: "notes", id: .number(String(id)))
            let timestamp = try Timestamp(Date(timeIntervalSince1970: TimeInterval(second)))
            return try Reference(AnyReference(note, far, relationship: .manyToMany, timestamp: timestamp), holder: note)
        }
        #expect(_RelationshipStorage<Note._Relationship_tags>(references).destination.ids == [7, 8])
    }
}
