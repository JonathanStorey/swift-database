import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// The relationship wrappers, which read relations and leave the JSON as it is.
struct ReferenceTests {
    struct Folder: Codable, Identifiable { var id: String }
    struct Tag: Codable, Identifiable { var id: Int }

    struct Note: Codable, Hashable, Identifiable {
        var id: String
        @Reference(Folder.self) var folder: Reference<Folder>?
        @References(Tag.self) var tags: [Reference<Tag>]

        init(id: String) { self.id = id }
    }

    let holder = Relation.Partner(name: "Note.tags", id: .string("n1"))

    func tag(_ id: Int, rank: Int? = nil, side: String = "Tag.notes") throws -> Reference<Tag> {
        var relation = Relation(holder, Relation.Partner(name: side, id: .number(String(id))))
        relation.setRank(rank, for: "Note.tags")
        return try Reference(relation, holder: holder)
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
        #expect(reference.relation.id == Relation(holder, Relation.Partner(name: "Tag.notes", id: .number("7"))).id)
    }

    @Test func aTargetThatDeclaresNothingIsNamedByItsType() throws {
        #expect(try tag(7, side: "Tag").to == "Tag")
    }

    @Test func aSelfRelationshipPointsAtTheOtherNote() throws {
        let other = Relation.Partner(name: "Note.related", id: .string("n2"))
        let mine = Relation.Partner(name: "Note.related", id: .string("n1"))
        let reference = try Reference<Note>(Relation(other, mine), holder: mine)
        #expect(reference.id == "n2")
        #expect(reference.from == "Note.related")
    }

    @Test func aReferenceThatCannotBeReadThrows() {
        let relation = Relation(holder, Relation.Partner(name: "Tag.notes", id: .string("not a number")))
        #expect(throws: DecodingError.self, "The target's id is not a Tag.ID.") { try Reference<Tag>(relation, holder: holder) }
        let stranger = Relation.Partner(name: "Note.tags", id: .string("n9"))
        #expect(throws: DecodingError.self, "The holder is not a partner.") { try Reference<Tag>(relation, holder: stranger) }
    }

    @Test func equalityIgnoresTheOrder() throws {
        #expect(try tag(7, rank: 1) == tag(7, rank: 5))
        #expect(try tag(7).hashValue == tag(7, rank: 5).hashValue)
        #expect(try tag(7) != tag(8))
    }

    @Test func referencesSortByRankWithUnrankedLast() throws {
        let references = References<Tag>([try tag(3), try tag(1, rank: 2), try tag(2, rank: 1), try tag(4)])
        #expect(references.wrappedValue.map(\.id) == [2, 1, 3, 4])
    }
}
