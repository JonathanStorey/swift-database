import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A relation's identity, order and encoding, without a database.
struct RelationTests {
    let note = Relation.Partner(name: "Note.tags", id: .string("n1"))
    let tag = Relation.Partner(name: "Tag.notes", id: .string("t1"))

    func json(_ relation: Relation) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(relation), as: UTF8.self)
    }

    @Test func theSameLinkMakesTheSameRowWhicheverSideMadeIt() throws {
        let fromNote = Relation(note, tag), fromTag = Relation(tag, note)
        #expect(fromNote.id == fromTag.id)
        #expect(try json(fromNote) == json(fromTag))
    }

    @Test func differentLinksHaveDifferentIDs() {
        let id = Relation(note, tag).id
        #expect(Relation(note, Relation.Partner(name: "Tag.notes", id: .string("t2"))).id != id)
        #expect(Relation(note, Relation.Partner(name: "Tag.pinned", id: .string("t1"))).id != id)
    }

    @Test func partnersAreWrittenByNameThenID() throws {
        let ranked = Relation.Partner(name: "Note.tags", id: .string("n1"), rank: 2)
        let text = try json(Relation(tag, ranked))
        #expect(text.hasSuffix(#""partners":[{"id":"\"n1\"","name":"Note.tags","rank":2},{"id":"\"t1\"","name":"Tag.notes"}]}"#))
    }

    @Test func aRankIsNotPartOfTheIdentity() {
        let ranked = Relation.Partner(name: "Note.tags", id: .string("n1"), rank: 5)
        #expect(ranked == note)
        #expect(Relation(ranked, tag).id == Relation(note, tag).id)
    }

    @Test func settingARankKeepsTwoPartnersAndTheID() {
        var relation = Relation(note, tag)
        let id = relation.id
        relation.setRank(3, for: "Note.tags")
        #expect(relation.rank(for: "Note.tags") == 3)
        #expect(relation.rank(for: "Tag.notes") == nil)
        #expect(relation.partners.count == 2)
        #expect(relation.id == id)

        relation.setRank(nil, for: "Note.tags")
        #expect(relation.rank(for: "Note.tags") == nil)
        relation.setRank(1, for: "Folder.notes")
        #expect(relation.partners.allSatisfy { $0.rank == nil }, "An unknown side changes nothing.")
    }

    @Test func aRelationRoundTrips() throws {
        var relation = Relation(note, tag)
        relation.setRank(4, for: "Tag.notes")
        let decoded = try JSONDecoder().decode(Relation.self, from: JSONEncoder().encode(relation))
        #expect(decoded.id == relation.id)
        #expect(decoded.partners == relation.partners)
        #expect(decoded.rank(for: "Tag.notes") == 4)
    }

    @Test func decodingDerivesTheID() throws {
        let text = #"{"id":"00000000-0000-0000-0000-000000000000","partners":[{"id":"\"t1\"","name":"Tag.notes"},{"id":"\"n1\"","name":"Note.tags"}]}"#
        let decoded = try JSONDecoder().decode(Relation.self, from: Data(text.utf8))
        #expect(decoded.id == Relation(note, tag).id)
    }

    @Test func decodingRefusesNoneMoreThanTwoOrTheSamePartnerTwice() {
        let none = #"{"id":"00000000-0000-0000-0000-000000000000","partners":[]}"#
        let three = #"{"id":"00000000-0000-0000-0000-000000000000","partners":[{"id":"\"n1\"","name":"Note.tags"},{"id":"\"t1\"","name":"Tag.notes"},{"id":"\"t2\"","name":"Tag.notes"}]}"#
        let same = #"{"id":"00000000-0000-0000-0000-000000000000","partners":[{"id":"\"n1\"","name":"Note.tags"},{"id":"\"n1\"","name":"Note.tags","rank":1}]}"#
        for text in [none, three, same] {
            #expect(throws: DecodingError.self, "\(text)") { try JSONDecoder().decode(Relation.self, from: Data(text.utf8)) }
        }
    }

    @Test func itsSchemaCanBeRecorded() throws {
        let text = try JSONSchema(for: Relation.self).description
        #expect(text.contains(#""id":{"type":"string","format":"uuid"}"#), "\(text)")
        #expect(text.contains(#""rank":{"type":"integer""#), "\(text)")
    }

    @Test func bothPartnersMayHoldOneSide() throws {
        let a = Relation.Partner(name: "Note.related", id: .string("a"))
        let b = Relation.Partner(name: "Note.related", id: .string("b"))
        var relation = Relation(b, a)
        #expect(relation.id == Relation(a, b).id)
        #expect(try json(relation).hasSuffix(#""partners":[{"id":"\"a\"","name":"Note.related"},{"id":"\"b\"","name":"Note.related"}]}"#))
        relation.setRank(2, for: "Note.related")
        #expect(relation.partners.allSatisfy { $0.rank == 2 })
    }

    @Test func aCompositeIDDigestsTheSameInAnyKeyOrder() throws {
        let ab = try JSONDecoder().decode(JSONRepresentation.self, from: Data(#"{"a":1,"b":2}"#.utf8))
        let ba = try JSONDecoder().decode(JSONRepresentation.self, from: Data(#"{"b":2,"a":1}"#.utf8))
        let first = Relation(Relation.Partner(name: "Pair.tags", id: ab), tag)
        let second = Relation(Relation.Partner(name: "Pair.tags", id: ba), tag)
        #expect(first.id == second.id)
        #expect(first.partners == second.partners, "The id is stored as canonical text.")
    }

    @Test func aPartnerStoresItsIDAsJSONText() {
        #expect(note.id == #""n1""#)
        #expect(Relation.Partner(name: "Pair.tags", id: .number("7")).id == "7")
    }
}
