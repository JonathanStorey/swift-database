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
        @Reference(from: \Folder.notes) var folder: Reference<Folder>
        @References var tags: References<Tag>
        @References var related: References<Note>
        init(id: String) { self.id = id }
    }

    let holder = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("n1"))

    /// A reference from the holder to the tag `id`, added at `timestamp`, to the tag's property `path`.
    func tag(_ id: Int, at timestamp: Timestamp = Timestamp(), path: String? = "notes") -> Relationship.Reference {
        let target = Relationship.Reference.Path(type: "Tag", path: path, id: .number(String(id)))
        return Relationship.Reference(source: holder, target: target, timestamp: timestamp)
    }

    /// The tags `references` hold for the holder, as decoding reads them.
    func tags(_ references: [Relationship.Reference]) -> [Int] {
        References<Tag>(references, from: holder, zone: nil).ids
    }

    /// The timestamp `second` seconds past 1970.
    func second(_ second: Int) throws -> Timestamp {
        try Timestamp(Date(timeIntervalSince1970: TimeInterval(second)))
    }

    @Test func theyStartEmpty() {
        let note = Note(id: "n1")
        #expect(note.folder == nil)
        #expect(note.folder.isEmpty && note.folder.id == nil)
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
        #expect(JSONRepresentation.Path(keyPath: \Note.folder.id) == ["_folder"], "A reference's id is the reference.")
        #expect(JSONRepresentation.Path(keyPath: \Tag.notes) == ["_notes"])
        #expect(JSONRepresentation.Path(keyPath: \Note.id) == ["id"])
    }

    @Test func referencesEncodeAsTheirTargetsIDs() throws {
        #expect(try JSONRepresentation(References<Tag>([7, 8])) == [7, 8])
        #expect(try JSONRepresentation(Reference<Tag>(References([7]))) == 7)
        #expect(try JSONRepresentation(nil as Reference<Tag>) == .null)
    }

    @Test func theSchemaRecordsEachRelationshipAsDeclared() throws {
        let note: String = try JSONSchema(for: Note.self).description
        for expected in [
            #""x-reference":"Note.folder: Reference<Folder>","x-source":"notes""#,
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
        let (older, newer) = (tag(2, at: try second(1)), tag(1, at: try second(2)))
        let tags = References<Tag>([newer, older], from: holder, zone: .null)
        #expect(tags.ids == [2, 1], "In the order they were added.")
        #expect(tags.map(\.id) == [2, 1], "Each element is a reference to its own target.")
        #expect(tags[1].references == tags, "An element knows the list it was read from.")
        #expect(tags.source == holder && tags.zone == .null)
        #expect(tags == References<Tag>([older, newer], from: holder, zone: .null))
        #expect(References<Tag>() != References<Tag>(source: holder), "Empty lists from different values differ.")
    }

    @Test func aReferenceReadsTheNewestOfItsProperty() {
        #expect(Reference<Folder>(References(["f1", "f2"])).id == "f2", "Should two devices each have set it.")
        #expect(Reference<Folder>(References(["f1"])) == Reference(References(["f1"], source: holder)), "Equal by the target alone.")
        #expect(Reference<Folder>(References(["f1"])).hashValue == Reference<Folder>(References(["f1"], source: holder)).hashValue)
        #expect(Reference<Folder>(References(["f1"])) != Reference(References(["f2"])))
        #expect(Reference<Folder>(References(["f1"])) != nil)
        #expect(Reference<Folder>(References([], source: holder)) == nil, "An empty property is nil, wherever it was read.")
    }

    @Test func aReferenceReadsTheOtherEndFromEitherSide() throws {
        let folder = Relationship.Reference.Path(type: "Folder", path: "notes", id: .string("f1"))
        let note = Relationship.Reference.Path(type: "Note", path: "folder", id: .string("n1"))
        let reference = Relationship.Reference(source: folder, target: note)
        #expect(References<Note>([reference], from: folder, zone: nil).ids == ["n1"])
        #expect(References<Folder>([reference], from: note, zone: nil).ids == ["f1"])
    }

    @Test func aSelfRelationshipPointsAtTheOtherNote() throws {
        let other = Relationship.Reference.Path(type: "Note", path: "related", id: .string("n2"))
        let mine = Relationship.Reference.Path(type: "Note", path: "related", id: .string("n1"))
        #expect(References<Note>([Relationship.Reference(source: other, target: mine)], from: mine, zone: nil).ids == ["n2"])
        #expect(References<Note>([Relationship.Reference(source: mine, target: other)], from: mine, zone: nil).ids == ["n2"], "Either end holds it.")
    }

    @Test func aReferenceThatCannotBeReadIsLeftOut() {
        let reference = Relationship.Reference(source: holder, target: Relationship.Reference.Path(type: "Tag", path: "notes", id: .string("not a number")))
        #expect(tags([reference, tag(7)]) == [7], "The target's id is not a Tag.ID.")
        let stranger = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("n9"))
        #expect(References<Tag>([tag(7)], from: stranger, zone: nil).isEmpty, "The holder is at neither end.")
    }

    @Test func referencesSortInTheOrderTheyWereAdded() throws {
        #expect(tags([tag(3, at: try second(4)), tag(1, at: try second(2)), tag(2, at: try second(1)), tag(4, at: try second(3))]) == [2, 1, 4, 3])
    }

    @Test func referencesWithOneTimestampSortByTheTargetsID() {
        let timestamp = Timestamp()
        #expect(tags([tag(3, at: timestamp), tag(1, at: timestamp), tag(2, at: timestamp)]) == [1, 2, 3])
    }
}
