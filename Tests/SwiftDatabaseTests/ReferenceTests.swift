import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// `@Reference` and `@References` properties and their references, which read references and leave the JSON as it is.
struct ReferenceTests {
    // The database pairs Note.tags with Tag.notes and Note.folder with Folder.notes. Note.related is a one-sided
    // reference.
    struct Folder: Codable, Identifiable {
        var id: String
        @References(to: Note.self, deleteRule: .cascade) var notes: References<Note>
        init(id: String) { self.id = id }
    }

    struct Tag: Codable, Identifiable {
        var id: Int
        @References(from: \Note.tags) var notes: References<Note>
        init(id: Int) { self.id = id }
    }

    struct Note: Codable, Hashable, Identifiable {
        var id: String
        @Reference(from: \Folder.notes) var folder: Reference<Folder>?
        @References var tags: References<Tag>
        @References var related: References<Note>
        init(id: String) { self.id = id }
    }

    let holder = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("n1"))

    /// A reference from the holder to the tag `id`, added at `timestamp`, to the tag's property `path`.
    func tag(_ id: Int, at timestamp: Timestamp = Timestamp(), path: String? = "notes") throws -> Reference<Tag> {
        let target = Relationship.Reference.Path(type: "Tag", path: path, id: .number(String(id)))
        let reference = Relationship.Reference(source: holder, target: target, timestamp: timestamp)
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

        let decoded = try JSONDecoder().decode(Note.self, from: Data(#"{"id":"n1","tags":[3]}"#.utf8))
        #expect(decoded.folder == nil, "Only the database fills a relationship.")
        #expect(decoded.tags.isEmpty)
    }

    @Test func aKeyPathFindsItsProperty() {
        #expect(JSONRepresentation.Path(keyPath: \Note.tags) == ["_tags"])
        #expect(JSONRepresentation.Path(keyPath: \Note.folder) == ["_folder"])
        #expect(JSONRepresentation.Path(keyPath: \Tag.notes) == ["_notes"])
        #expect(JSONRepresentation.Path(keyPath: \Note.id) == ["id"])
    }

    @Test func aReferenceEncodesAsItsTargetsID() throws {
        #expect(try JSONRepresentation(try tag(7)) == 7)
    }

    @Test func theSchemaRecordsEachRelationshipAsDeclared() throws {
        let note: String = try JSONSchema(for: Note.self).description
        for expected in [
            #""x-reference":"Note.folder: Reference<Folder>?","x-source":"notes""#,
            #""x-reference":"Note.tags: References<Tag>""#,
            #""x-reference":"Note.related: References<Note>""#,
            #""required":["id"]"#,
        ] {
            #expect(note.contains(expected), "\(expected) in \(note)")
        }
        #expect(!note.contains("nullify"), "The default rule is left out: \(note)")
        let tag: String = try JSONSchema(for: Tag.self).description
        #expect(tag.contains(#""x-reference":"Tag.notes: References<Note>","x-source":"tags""#), "\(tag)")
        let folder: String = try JSONSchema(for: Folder.self).description
        #expect(folder.contains(#""x-delete-rule":"cascade","x-reference":"Folder.notes: References<Note>""#), "\(folder)")
    }

    @Test func aHolderRoundTripsThroughTheDatabaseWithEmptyRelationships() throws {
        let database = try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil)
        try database.transaction { $0.insert(Note(id: "n1")) }
        let fetched = try #require(try database.fetch(Note.self, id: "n1"))
        #expect(fetched.folder == nil)
        #expect(fetched.tags.isEmpty)
    }

    @Test func referencesListInTheOrderTheyWereAddedWithTheirSource() throws {
        let (older, newer) = (try tag(2, at: second(1)), try tag(1, at: second(2)))
        let tags = References<Tag>([newer, older], source: holder, zone: .null)
        #expect(tags.map(\.id) == [2, 1], "In the order they were added.")
        #expect(tags.source == holder && tags.zone == .null)
        #expect(tags == References<Tag>([older, newer], source: holder, zone: .null))
        #expect(References<Tag>() != References<Tag>(source: holder), "Empty lists from different values differ.")
    }

    @Test func aReferenceReadsItsTarget() throws {
        let reference = try tag(7)
        #expect(reference.id == 7)
        #expect(reference.value.id == Relationship.Reference(source: holder, target: Relationship.Reference.Path(type: "Tag", path: "notes", id: .number("7"))).id)
        #expect(try tag(7, path: nil).id == 7, "A one-sided reference reads its target too.")
    }

    @Test func aReferenceReadsTheOtherEndFromEitherSide() throws {
        let folder = Relationship.Reference.Path(type: "Folder", path: "notes", id: .string("f1"))
        let note = Relationship.Reference.Path(type: "Note", path: "folder", id: .string("n1"))
        let reference = Relationship.Reference(source: folder, target: note)
        #expect(try Reference<Note>(reference, holder: folder).id == "n1")
        #expect(try Reference<Folder>(reference, holder: note).id == "f1")
    }

    @Test func aSelfRelationshipPointsAtTheOtherNote() throws {
        let other = Relationship.Reference.Path(type: "Note", path: "related", id: .string("n2"))
        let mine = Relationship.Reference.Path(type: "Note", path: "related", id: .string("n1"))
        #expect(try Reference<Note>(Relationship.Reference(source: other, target: mine), holder: mine).id == "n2")
        #expect(try Reference<Note>(Relationship.Reference(source: mine, target: other), holder: mine).id == "n2", "Either end holds it.")
    }

    @Test func aReferenceThatCannotBeReadThrows() {
        let reference = Relationship.Reference(source: holder, target: Relationship.Reference.Path(type: "Tag", path: "notes", id: .string("not a number")))
        #expect(throws: DecodingError.self, "The target's id is not a Tag.ID.") { try Reference<Tag>(reference, holder: holder) }
        let stranger = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("n9"))
        #expect(throws: DecodingError.self, "The holder is not a path.") { try Reference<Tag>(reference, holder: stranger) }
    }

    @Test func equalityIgnoresWhenTheyWereAdded() throws {
        #expect(try tag(7, at: second(1)) == tag(7, at: second(5)))
        #expect(try tag(7).hashValue == tag(7, at: second(5)).hashValue)
        #expect(try tag(7) != tag(8))
    }

    @Test func referencesSortInTheOrderTheyWereAdded() throws {
        let references = [try tag(3, at: second(4)), try tag(1, at: second(2)), try tag(2, at: second(1)), try tag(4, at: second(3))]
        #expect(references.sorted().map(\.id) == [2, 1, 4, 3])
    }

    @Test func referencesWithOneTimestampSortByTheTargetsID() throws {
        let timestamp = Timestamp()
        #expect([try tag(3, at: timestamp), try tag(1, at: timestamp), try tag(2, at: timestamp)].sorted().map(\.id) == [1, 2, 3])
    }
}
