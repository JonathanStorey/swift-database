import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A chore after it gained a property of each kind the database fills from the start.
private struct Chore: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var isDone: Bool
    var minutes: Int
    var tags: [String]
}

/// A list whose chores gained properties.
private struct Checklist: Codable, Identifiable {
    var id: String
    var chores: [Chore]
}

private enum Mood: String, Codable, CaseIterable { case calm, busy }

/// A type that gained an enum no kind fills.
private struct Entry: Codable, Identifiable {
    var id: String
    var mood: Mood
}

private enum Priority: String, Codable, CaseIterable, JSONDefaultable {
    case low, high
    static var defaultValue: Priority { .low }
}

/// A type that gained an enum with its own default.
private struct Errand: Codable, Identifiable {
    var id: String
    var priority: Priority
}

/// Values an older version saved, before properties were added.
struct OlderValueTests {
    let tag = Data([1, 2, 3])

    @Test func fetchFillsKeysAnOlderVersionNeverWrote() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, type: "Chore", tag: tag)])
        #expect(try database.fetch(Chore.self, id: "1") == Chore(id: "1", title: "A", isDone: false, minutes: 0, tags: []))
    }

    @Test func fetchFillsNestedValues() throws {
        let database = try LocalDatabase(for: [Checklist.self], file: nil)
        try database.save(server: [server(#"{"id":"1","chores":[{"id":"c","title":"A"}]}"#, type: "Checklist", tag: tag)])
        #expect(try database.fetch(Checklist.self, id: "1")?.chores == [Chore(id: "c", title: "A", isDone: false, minutes: 0, tags: [])])
    }

    @Test func aTypeSuppliesItsOwnDefault() throws {
        let database = try LocalDatabase(for: [Entry.self, Errand.self], file: nil)
        try database.save(server: [server(#"{"id":"1"}"#, type: "Entry", tag: tag), server(#"{"id":"1"}"#, type: "Errand", tag: tag)])
        #expect(try database.fetch(Entry.self, id: "1") == nil, "No kind fills an enum.")
        #expect(try database.fetch(Errand.self, id: "1")?.priority == .low)
    }

    @Test func withoutDefaultsAnOlderValueIsFetchedAsMissing() throws {
        let database = try LocalDatabase(for: [Chore.self, Errand.self], file: nil)
        database.defaults = []
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, type: "Chore", tag: tag), server(#"{"id":"1"}"#, type: "Errand", tag: tag)])
        #expect(try database.fetch(Chore.self, id: "1") == nil)
        #expect(try database.fetch(Errand.self, id: "1")?.priority == .low, "A type's own default needs no kind.")
    }

    @Test func onlyAMissingKeyIsFilled() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","isDone":"yes"}"#, type: "Chore", tag: tag)])
        #expect(try database.fetch(Chore.self, id: "1") == nil)
    }

    @Test func anAppInsertOverAnOlderValueIsSaved() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, type: "Chore", tag: tag)])
        var chore = try #require(try database.fetch(Chore.self, id: "1"))
        chore.isDone = true
        try database.transaction { $0.insert(chore) }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A","isDone":true,"minutes":0,"tags":[]}"#))
        #expect(row.tag == "010203")
        #expect(try database.pending().count == 1)
    }

    @Test func anOlderServerValueMergesWithLocalChanges() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"A","isDone":true,"minutes":0,"tags":[]}"#, type: "Chore")
        // An older device renames it, and never writes the properties added since.
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, type: "Chore", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","isDone":true,"minutes":0,"tags":[]}"#))
        #expect(row.revert != nil)
        #expect(row.tag == "010203")
    }

    @Test func aKeyOfAnotherTypeStaysAsTheServerSentItAndTheRestMerges() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"B"}"#, type: "Chore")
        // Another version made `minutes` text.
        try database.save(server: [server(#"{"id":"1","title":"A","minutes":"many"}"#, type: "Chore", tag: tag)])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"B","minutes":"many"}"#))
        #expect(try database.pending().count == 1)
    }

    @Test func anInsertKeepsKeysOfAnotherTypeAndSavesTheRest() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","minutes":"many"}"#, type: "Chore", tag: tag)])
        try database.transaction { $0.insert(Chore(id: "1", title: "C", isDone: true, minutes: 0, tags: [])) }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"C","isDone":true,"minutes":"many","tags":[]}"#))
        #expect(row.tag == "010203")
        #expect(try database.pending().count == 1)
    }

    @Test func anUnknownCaseIsKept() throws {
        let database = try LocalDatabase(for: [Entry.self], file: nil)
        try database.save(server: [server(#"{"id":"1","mood":"sleepy","note":"x"}"#, type: "Entry", tag: tag)])
        try database.transaction { $0.insert(Entry(id: "1", mood: .calm)) }
        #expect(try database.row("1").value == json(#"{"id":"1","mood":"sleepy","note":"x"}"#))
        #expect(try database.pending().isEmpty, "The only key the app changed is one it cannot read.")
    }
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}
