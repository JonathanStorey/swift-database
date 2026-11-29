import Foundation
@testable import SwiftDatabase
import Testing

private struct Note: Codable, Identifiable {
    var id: Int
    var text: String
}

struct ChangeTests {
    @Test func insertsFromApp() throws {
        guard case .insert(let row) = Database.Change.insert(Note(id: 1, text: "Hi"), store: "zone") else {
            Issue.record("expected insert"); return
        }
        #expect(row.id == Database.Row.ID(type: "Note", key: "1", store: "zone"))
        #expect(row.json != nil && !row.isPending)
    }

    @Test func removesFromApp() {
        guard case .remove(let row) = Database.Change.remove(Note(id: 1, text: "Hi")) else {
            Issue.record("expected remove"); return
        }
        #expect(row.id == Database.Row.ID(type: "Note", key: "1"))
        #expect(row.json == nil && !row.isPending)
    }

    @Test func insertsFromServer() {
        let change = Database.Change.insert(type: "Note", key: "1", store: "zone", json: Data(#"{"id":1}"#.utf8), tag: Data([1]))
        guard case .insert(let row) = change else { Issue.record("expected insert"); return }
        #expect(row.id == Database.Row.ID(type: "Note", key: "1", store: "zone"))
        #expect(!row.isPending && row.tag == Data([1]))
    }

    @Test func removesFromServer() {
        guard case .remove(let row) = Database.Change.remove(type: "Note", key: "1", store: .default) else {
            Issue.record("expected remove"); return
        }
        #expect(row.json == nil && row.tag == nil)
    }

    @Test func removesByTypeAndID() {
        #expect(Database.Change.remove(Note.self, id: 1, store: "zone") == Database.Change.remove(Note(id: 1, text: "Hi"), store: "zone"))
    }
}
