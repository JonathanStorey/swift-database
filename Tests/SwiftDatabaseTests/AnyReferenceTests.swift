import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A link's identity, order and encoding, without a database.
struct AnyReferenceTests {
    let note = AnyReference.Path(type: "Note", path: "tags", id: .string("n1"))
    let tag = AnyReference.Path(type: "Tag", path: "notes", id: .string("t1"))

    func json(_ reference: AnyReference) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(reference), as: UTF8.self)
    }

    @Test func theSameLinkMakesTheSameRowWhicheverSideMadeIt() {
        #expect(AnyReference(note, tag, relationship: .manyToMany).id == AnyReference(tag, note, relationship: .manyToMany).id)
    }

    @Test func theIDIsTheLinksChecksum() {
        let reference = AnyReference(tag, note, relationship: .manyToMany)
        #expect(reference.checksum().uuid == reference.id)
    }

    @Test func differentLinksHaveDifferentIDs() {
        let id = AnyReference(note, tag, relationship: .manyToMany).id
        #expect(AnyReference(note, AnyReference.Path(type: "Tag", path: "notes", id: .string("t2")), relationship: .manyToMany).id != id)
        #expect(AnyReference(note, AnyReference.Path(type: "Tag", path: "pinned", id: .string("t1")), relationship: .manyToMany).id != id)
    }

    @Test func aPointerAndARelationshipBetweenTheSameValuesDiffer() {
        let pointer = AnyReference(note, AnyReference.Path(type: "Tag", path: nil, id: .string("t1")), relationship: .toMany)
        #expect(pointer.id != AnyReference(note, tag, relationship: .manyToMany).id)
    }

    @Test func theRelationshipAndTimestampAreNotPartOfTheIdentity() throws {
        let first = AnyReference(note, tag, relationship: .manyToMany, timestamp: try Timestamp(Date(timeIntervalSince1970: 1)))
        let second = AnyReference(note, tag, relationship: .oneToMany, timestamp: try Timestamp(Date(timeIntervalSince1970: 2)))
        #expect(first.id == second.id)
    }

    @Test func pathsAreWrittenInTheOrderGiven() throws {
        let folder = AnyReference.Path(type: "Folder", path: "notes", id: .string("f1"))
        let child = AnyReference.Path(type: "Note", path: "folder", id: .string("n1"))
        let text = try json(AnyReference(folder, child, relationship: .oneToMany))
        #expect(text.contains(#""paths":[{"id":"\"f1\"","path":"notes","type":"Folder"},{"id":"\"n1\"","path":"folder","type":"Note"}]"#), "\(text)")
        #expect(text.contains(#""relationship":"oneToMany""#), "\(text)")
    }

    @Test func aPointersFarSideHasNoProperty() throws {
        let far = AnyReference.Path(type: "Tag", path: nil, id: .string("t1"))
        #expect(far.name == "Tag")
        #expect(note.name == "Note.tags")
        let text = try json(AnyReference(note, far, relationship: .toMany))
        #expect(text.contains(#"{"id":"\"t1\"","type":"Tag"}"#), "\(text)")
    }

    @Test func aLinkRoundTrips() throws {
        let reference = AnyReference(tag, note, relationship: .manyToMany)
        let decoded = try JSONDecoder().decode(AnyReference.self, from: JSONEncoder().encode(reference))
        #expect(decoded.id == reference.id)
        #expect(decoded.paths == reference.paths)
        #expect(decoded.relationship == .manyToMany)
        #expect(decoded.timestamp == reference.timestamp)
    }

    @Test func decodingDerivesTheID() throws {
        let timestamp = try JSONEncoder().encode(Timestamp())
        let text = #"{"id":"00000000-0000-0000-0000-000000000000","paths":[{"type":"Tag","path":"notes","id":"\"t1\""},{"type":"Note","path":"tags","id":"\"n1\""}],"relationship":"manyToMany","timestamp":"# + String(decoding: timestamp, as: UTF8.self) + "}"
        let decoded = try JSONDecoder().decode(AnyReference.self, from: Data(text.utf8))
        #expect(decoded.id == AnyReference(note, tag, relationship: .manyToMany).id)
    }

    @Test func decodingRefusesNoneMoreThanTwoOrTheSamePathTwice() throws {
        let timestamp = String(decoding: try JSONEncoder().encode(Timestamp()), as: UTF8.self)
        let n1 = #"{"type":"Note","path":"tags","id":"\"n1\""}"#
        let t1 = #"{"type":"Tag","path":"notes","id":"\"t1\""}"#
        let t2 = #"{"type":"Tag","path":"notes","id":"\"t2\""}"#
        for paths in ["[]", "[\(n1),\(t1),\(t2)]", "[\(n1),\(n1)]"] {
            let text = #"{"id":"00000000-0000-0000-0000-000000000000","relationship":"manyToMany","timestamp":"# + timestamp + #","paths":"# + paths + "}"
            #expect(throws: DecodingError.self, "\(paths)") { try JSONDecoder().decode(AnyReference.self, from: Data(text.utf8)) }
        }
    }

    @Test func decodingRefusesATimestampThatIsNotVersion7() {
        let text = #"{"id":"00000000-0000-0000-0000-000000000000","paths":[{"type":"Note","path":"tags","id":"\"n1\""},{"type":"Tag","path":"notes","id":"\"t1\""}],"relationship":"manyToMany","timestamp":"00000000-0000-4000-8000-000000000000"}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AnyReference.self, from: Data(text.utf8)) }
    }

    @Test func itsSchemaCanBeRecorded() throws {
        let text = try JSONSchema(for: AnyReference.self).description
        #expect(text.contains(#""id":{"type":"string","format":"uuid"}"#), "\(text)")
        #expect(text.contains(#""timestamp":{"type":"string","format":"uuid","x-uuid-version":"7"}"#), "\(text)")
        #expect(text.contains(#""relationship":{"type":"string""#), "\(text)")
    }

    @Test func bothPathsMayHoldOneSide() throws {
        let a = AnyReference.Path(type: "Person", path: "friends", id: .string("a"))
        let b = AnyReference.Path(type: "Person", path: "friends", id: .string("b"))
        #expect(AnyReference(b, a, relationship: .manyToMany).id == AnyReference(a, b, relationship: .manyToMany).id)
    }

    @Test func aCompositeIDDigestsTheSameInAnyKeyOrder() throws {
        let ab = try JSONDecoder().decode(JSONRepresentation.self, from: Data(#"{"a":1,"b":2}"#.utf8))
        let ba = try JSONDecoder().decode(JSONRepresentation.self, from: Data(#"{"b":2,"a":1}"#.utf8))
        let first = AnyReference(AnyReference.Path(type: "Pair", path: "tags", id: ab), tag, relationship: .manyToMany)
        let second = AnyReference(AnyReference.Path(type: "Pair", path: "tags", id: ba), tag, relationship: .manyToMany)
        #expect(first.id == second.id)
        #expect(first.paths == second.paths, "The id is stored as canonical text.")
    }

    @Test func aPathStoresItsIDAsJSONText() {
        #expect(note.id == #""n1""#)
        #expect(AnyReference.Path(type: "Pair", path: "tags", id: .number("7")).id == "7")
    }
}
