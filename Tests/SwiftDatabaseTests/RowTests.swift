import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

private struct Note: Codable, Identifiable {
    var id: Int
    var text: String
}

private struct Tagged: Codable, Identifiable {
    var id: String
}

struct RowTests {
    @Test func readsKeyFromEncodedID() throws {
        let row = Database.Row(Note(id: 42, text: "Hi"), store: "zone")
        #expect(row.id == Database.Row.ID(type: "Note", key: "42", store: "zone"))
        #expect(row.tag == nil)
        let json = try #require(row.json)
        #expect(JSONRepresentation(data: json) == JSONRepresentation(text: #"{"id":42,"text":"Hi"}"#))
    }

    @Test func defaultsToDefaultStore() {
        let row = Database.Row(Tagged(id: "a"))
        #expect(row.id == Database.Row.ID(type: "Tagged", key: "a"))
    }

    @Test func marksPendingRows() throws {
        let id = Database.Row.ID(type: "Note", key: "7")
        let app = Database.Row(Note(id: 7, text: "Hi"))
        #expect(!app.isPending)
        let base = try #require(JSONRepresentation(text: #"{"id":7}"#))
        let ours = try #require(JSONRepresentation(text: #"{"id":7,"text":"Hi"}"#))
        var sent = Database.Row(id: id, json: Data(ours.description.utf8), tag: nil, revert: base.difference(from: ours))
        sent.tag = Data([2])
        #expect(sent.isPending)
    }
}
