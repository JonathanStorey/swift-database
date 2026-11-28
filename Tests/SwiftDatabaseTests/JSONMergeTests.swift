@testable import SwiftDatabase
import Testing
import Versioning

private struct Entry: Codable, Identifiable, Equatable {
    var id: Int
    var text: String
}

private struct Note: Codable, Equatable {
    var title: String
    var tags: Set<String>
    var entries: [Entry]
}

private let noteSchema = try! JSONSchema(for: Note.self)

/// Merges three notes and decodes the result.
private func merge(
    base: Note, ours: Note, theirs: Note, favoring: KeepMerge<JSONRepresentation> = .ours, schema: JSONSchema? = noteSchema
) throws -> (merged: Note, conflicts: [JSONRepresentation.Path]) {
    let result = try JSONMerge(favoring: favoring, using: schema)
        .merged(JSONRepresentation(ours), JSONRepresentation(theirs), base: JSONRepresentation(base))
    return (try result.merged.decode(Note.self), result.conflicts)
}

struct JSONMergeTests {
    fileprivate let base = Note(title: "Plan", tags: ["home"], entries: [Entry(id: 1, text: "one"), Entry(id: 2, text: "two")])

    @Test func keepsChangesFromBothSides() throws {
        var ours = base, theirs = base
        ours.title = "Weekend plan"
        theirs.tags.insert("garden")
        let result = try merge(base: base, ours: ours, theirs: theirs)
        #expect(result.merged.title == "Weekend plan")
        #expect(result.merged.tags == ["home", "garden"])
        #expect(result.conflicts.isEmpty)
    }

    @Test func conflictsTakeTheFavoredSide() throws {
        var ours = base, theirs = base
        ours.title = "Ours"
        theirs.title = "Theirs"
        let favoringOurs = try merge(base: base, ours: ours, theirs: theirs, favoring: .ours)
        let favoringTheirs = try merge(base: base, ours: ours, theirs: theirs, favoring: .theirs)
        #expect(favoringOurs.merged.title == "Ours")
        #expect(favoringTheirs.merged.title == "Theirs")
        #expect(favoringOurs.conflicts == [["title"]])
    }

    @Test func mergesSetsByMembership() throws {
        var ours = base, theirs = base
        ours.tags = ["work"]
        theirs.tags = ["home", "garden"]
        #expect(try merge(base: base, ours: ours, theirs: theirs).merged.tags == ["work", "garden"])
    }

    @Test func mergesIdentifiedArraysByID() throws {
        var ours = base, theirs = base
        ours.entries = [Entry(id: 2, text: "two"), Entry(id: 1, text: "one, edited by us")]
        theirs.entries = [Entry(id: 1, text: "one"), Entry(id: 2, text: "two, edited by them"), Entry(id: 3, text: "three")]
        let result = try merge(base: base, ours: ours, theirs: theirs)
        let texts = Dictionary(uniqueKeysWithValues: result.merged.entries.map { ($0.id, $0.text) })
        #expect(texts == [1: "one, edited by us", 2: "two, edited by them", 3: "three"])
        #expect(result.conflicts.isEmpty)
    }

    @Test func removalBeatsAnUnchangedElement() throws {
        var ours = base, theirs = base
        ours.entries = [Entry(id: 2, text: "two"), Entry(id: 1, text: "one, edited by us")]
        theirs.entries = [Entry(id: 1, text: "one")]
        let result = try merge(base: base, ours: ours, theirs: theirs)
        #expect(result.merged.entries == [Entry(id: 1, text: "one, edited by us")])
    }

    @Test func mergesJSONText() {
        let merge = JSONMerge(favoring: .theirs, using: noteSchema)
        let base = #"{"title":"Plan","tags":["home"],"entries":[]}"#
        let ours = #"{"title":"Ours","tags":["home"],"entries":[]}"#
        let theirs = #"{"entries":[],"tags":["home","garden"],"title":"Theirs"}"#
        let merged = JSONRepresentation(text: merge.merge(base: base, ours: ours, theirs: theirs))
        #expect(merged?["title"] == "Theirs")
        #expect(merge.merge(base: nil, ours: "not json", theirs: theirs) == theirs)
    }

    @Test func infersSchemaWhenNoneGiven() throws {
        var ours = base, theirs = base
        ours.title = "Ours"
        ours.entries = [Entry(id: 2, text: "two"), Entry(id: 1, text: "one, edited by us")]
        theirs.title = "Theirs"
        theirs.entries = [Entry(id: 1, text: "one"), Entry(id: 2, text: "two, edited by them"), Entry(id: 3, text: "three")]
        let result = try merge(base: base, ours: ours, theirs: theirs, favoring: .theirs, schema: nil)
        let texts = Dictionary(uniqueKeysWithValues: result.merged.entries.map { ($0.id, $0.text) })
        #expect(result.merged.title == "Theirs")
        #expect(texts == [1: "one, edited by us", 2: "two, edited by them", 3: "three"])
        #expect(result.conflicts == [["title"]])
    }

    @Test func infersOptionalsAndNumbers() {
        let schema = JSONSchema(inferredFrom: [["count": 1, "note": nil], ["count": 2.5]])
        #expect(schema == .object([(key: "count", value: .number), (key: "note", value: .optional(.null))]))
    }
}
