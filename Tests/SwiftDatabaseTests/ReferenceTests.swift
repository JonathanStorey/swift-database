import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// The relationship wrappers, which read links and leave the JSON as it is.
struct ReferenceTests {
    struct Folder: Codable, Identifiable { var id: String }
    struct Tag: Codable, Identifiable { var id: Int }

    struct Note: Codable, Hashable, Identifiable {
        var id: String
        @Reference(Folder.self) var folder: Reference<Folder>?
        @References(Tag.self) var tags: [Reference<Tag>]

        init(id: String) { self.id = id }
    }

    let holder = AnyReference.Path(type: "Note", path: "tags", id: .string("n1"))

    /// A reference from the holder to the tag `id`, linked at `timestamp`, to the tag's property `path`.
    func tag(_ id: Int, at timestamp: Timestamp = Timestamp(), path: String? = "notes") throws -> Reference<Tag> {
        let target = AnyReference.Path(type: "Tag", path: path, id: .number(String(id)))
        let reference = AnyReference(holder, target, relationship: path == nil ? .toMany : .manyToMany, timestamp: timestamp)
        return try Reference(reference, holder: holder)
    }

    @Test func theWrappersStartEmpty() {
        let note = Note(id: "n1")
        #expect(note.folder == nil)
        #expect(note.tags.isEmpty)
    }

    @Test func theJSONLeavesThemOut() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(Note(id: "n1")), as: UTF8.self) == #"{"id":"n1"}"#)

        let text = #"{"id":"n1","folder":{"id":"f1"},"tags":[1,2]}"#
        let decoded = try JSONDecoder().decode(Note.self, from: Data(text.utf8))
        #expect(decoded.folder == nil, "Only the database fills a reference.")
        #expect(decoded.tags.isEmpty)
    }

    @Test func theSchemaLeavesThemOut() throws {
        let text = try JSONSchema(for: Note.self).description
        #expect(!text.contains("folder"), "\(text)")
        #expect(!text.contains("tags"), "\(text)")
    }

    @Test func aReferenceReadsItsTargetAndBothSides() throws {
        let reference = try tag(7)
        #expect(reference.id == 7)
        #expect(reference.from == "Note.tags")
        #expect(reference.to == "Tag.notes")
        #expect(reference.wrappedValue == reference)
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

    /// The timestamp `second` seconds past 1970.
    func second(_ second: Int) throws -> Timestamp {
        try Timestamp(Date(timeIntervalSince1970: TimeInterval(second)))
    }

    @Test func equalityIgnoresWhenTheyWereLinked() throws {
        #expect(try tag(7, at: second(1)) == tag(7, at: second(5)))
        #expect(try tag(7).hashValue == tag(7, at: second(5)).hashValue)
        #expect(try tag(7) != tag(8))
    }

    @Test func referencesSortInTheOrderTheyWereLinked() throws {
        let references = References<Tag>([try tag(3, at: second(4)), try tag(1, at: second(2)), try tag(2, at: second(1)), try tag(4, at: second(3))])
        #expect(references.wrappedValue.map(\.id) == [2, 1, 4, 3])
    }

    @Test func linksWithOneTimestampSortByTheTargetsID() throws {
        let timestamp = Timestamp()
        let references = References<Tag>([try tag(3, at: timestamp), try tag(1, at: timestamp), try tag(2, at: timestamp)])
        #expect(references.wrappedValue.map(\.id) == [1, 2, 3])
    }
}

/// The wrappers' projected value, which names what they point at in Swift types and key paths.
struct DestinationTests {
    struct Folder: Codable, Identifiable {
        var id: String
        @References(Note.self) var notes: [Reference<Note>]
        init(id: String) { self.id = id }
    }

    struct Tag: Codable, Identifiable {
        var id: Int
        @References(Note.self) var notes: [Reference<Note>]
        init(id: Int) { self.id = id }
    }

    struct Profile: Codable, Identifiable {
        var id: String
        @Reference(Note.self) var note: Reference<Note>?
        init(id: String) { self.id = id }
    }

    struct Note: Codable, Identifiable {
        var id: String
        @Reference(Folder.self) var folder: Reference<Folder>?
        @Reference(Profile.self) var profile: Reference<Profile>?
        @References(Tag.self) var tags: [Reference<Tag>]
        init(id: String) { self.id = id }
    }

    let note = AnyReference.Path(type: "Note", path: "tags", id: .string("n1"))

    /// A reference from the note's `tags` to the tag `id`, whose far path is the tag's property `path`.
    func tag(_ id: Int, path: String? = "notes", type: String = "Tag") throws -> Reference<Tag> {
        let far = AnyReference.Path(type: type, path: path, id: .number(String(id)))
        return try Reference(AnyReference(note, far, relationship: path == nil ? .toMany : .manyToMany), holder: note)
    }

    @Test func anEmptyPropertyKnowsOnlyItsType() {
        let destination = References<Tag>(Tag.self).projectedValue
        #expect(destination.type == Tag.self)
        #expect(destination.inverse == nil)
        #expect(destination.ids.isEmpty)
        #expect(Note(id: "n1").$folder.ids.isEmpty)
    }

    @Test func aManyToManyInverseReadsThePropertyPointingBack() throws {
        let destination = References<Tag>([try tag(7), try tag(8)]).projectedValue
        #expect(destination.ids.count == 2)
        let inverse = try #require(destination.inverse)
        #expect(inverse is KeyPath<Tag, [Reference<Note>]>)
        #expect(Tag(id: 7)[keyPath: inverse] as? [Reference<Note>] == [])
    }

    @Test func aToOneInverseReadsAnOptionalReference() throws {
        let holder = AnyReference.Path(type: "Note", path: "profile", id: .string("n1"))
        let far = AnyReference.Path(type: "Profile", path: "note", id: .string("p1"))
        let reference = try Reference<Profile>(AnyReference(holder, far, relationship: .oneToOne), holder: holder)
        #expect(reference.projectedValue.ids == ["p1"])
        #expect(reference.projectedValue.inverse is KeyPath<Profile, Reference<Note>?>)
    }

    @Test func theOneSideOfAOneToManyPointsBackThroughTheList() throws {
        let folder = AnyReference.Path(type: "Folder", path: "notes", id: .string("f1"))
        let child = AnyReference.Path(type: "Note", path: "folder", id: .string("n1"))
        let reference = try Reference<Folder>(AnyReference(folder, child, relationship: .oneToMany), holder: child)
        #expect(reference.projectedValue.inverse is KeyPath<Folder, [Reference<Note>]>)
    }

    @Test func aPointerHasNoInverse() throws {
        #expect(References<Tag>([try tag(7, path: nil)]).projectedValue.inverse == nil)
    }

    @Test func aFarPathOfAnotherTypeOrPropertyHasNoInverse() throws {
        #expect(References<Tag>([try tag(7, type: "Label")]).projectedValue.inverse == nil)
        #expect(References<Tag>([try tag(7, path: "missing")]).projectedValue.inverse == nil)
    }
}
