import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

private struct Tag: Codable, Identifiable {
    var id: String
}

private struct Part: Codable, Identifiable {
    var id: Int
}

private struct Card: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    @References(to: Tag.self) var tagIDs: [Tag.ID]
    @References(to: Part.self, .deleteSelf) var partIDs: [Part.ID]
}

private struct Drawer: Codable {
    @References(to: Tag.self) var tagIDs: [Tag.ID]
}

/// References inside a nested object, which no server can send as references.
private struct Cabinet: Codable, Identifiable {
    var id: String
    var drawer: Drawer
}

struct ReferencesTests {
    let json = #"{"id":"1","partIDs":[3,1,2],"tagIDs":["T2","T1"],"title":"T"}"#

    /// A card holding references, which only decoding can make.
    fileprivate func card() throws -> Card {
        try JSONDecoder().decode(Card.self, from: Data(json.utf8))
    }

    func text(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test func aValueBuiltInCodeHoldsNoReferences() throws {
        let card = Card(id: "1", title: "T")
        #expect(card.tagIDs.isEmpty)
        #expect(card.$tagIDs == nil)
        #expect(try text(card) == #"{"id":"1","title":"T"}"#, "An empty list is left out.")
    }

    @Test func itDecodesAndEncodesThePlainIDsInOrder() throws {
        let card = try card()
        #expect(card.tagIDs == ["T2", "T1"])
        #expect(card.partIDs == [3, 1, 2])
        #expect(try text(card) == json)
        #expect(card.$tagIDs == nil, "Only the database knows the zone.")
    }

    @Test func theSchemaNamesTheTargetAndTheAction() throws {
        let text = try JSONSchema(for: Card.self).description
        #expect(text.contains(#""x-reference":"Tag""#))
        #expect(text.contains(#""x-reference":"Part""#))
        #expect(text.contains(#""x-delete-self""#))
        #expect(text.contains(#""required":["id","title"]"#), "A list of references is optional.")
    }

    @Test func aFetchedListKnowsEachAddress() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        let card = try card()
        try database.receive(card, type: "Card", id: "1", in: "Work")
        let fetched = try #require(try database.fetch(Card.self, id: "1", in: "Work"))
        #expect(fetched == card, "Equality compares the ids alone.")
        #expect(fetched.hashValue == card.hashValue)
        #expect(fetched.$tagIDs == [ReferenceID<Tag>(id: "T2", zone: "Work"), ReferenceID<Tag>(id: "T1", zone: "Work")])
        #expect(fetched.$partIDs?.map(\.id) == [3, 1, 2])
    }

    @Test func aNestedListThrows() {
        #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Cabinet.self], file: nil) }
    }
}
