import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A value that is neither `Codable`, `Hashable` nor `Sendable`.
private final class Cache {
    var count = 0
}

private struct Sketch: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    @Transient var cache: Cache? = nil
    @Transient var isSelected: Bool? = nil
}

struct TransientTests {
    fileprivate var sketch: Sketch {
        Sketch(id: "1", title: "T", cache: Cache(), isSelected: true)
    }

    @Test func itIsSettableAndCopiedWithItsStruct() {
        var sketch = sketch
        sketch.isSelected = false
        sketch.cache?.count = 3
        let copy = sketch
        sketch.isSelected = nil
        #expect(copy.isSelected == false, "A copy keeps its own value.")
        #expect(copy.cache?.count == 3)
        #expect(sketch.isSelected == nil)
    }

    @Test func itIsNeverEncoded() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(sketch), as: UTF8.self) == #"{"id":"1","title":"T"}"#)
    }

    @Test func itDecodesAsNilWhateverTheJSONHolds() throws {
        let decoded = try JSONDecoder().decode(Sketch.self, from: Data(#"{"id":"1","title":"T","isSelected":true}"#.utf8))
        #expect(decoded.isSelected == nil)
        #expect(decoded.cache == nil)
    }

    @Test func itTakesNoPartInEquality() {
        var other = sketch
        other.isSelected = nil
        other.cache = nil
        #expect(other == sketch)
        #expect(other.hashValue == sketch.hashValue)
    }

    @Test func itIsLeftOutOfTheSchema() throws {
        let text = try JSONSchema(for: Sketch.self).description
        #expect(!text.contains("cache"))
        #expect(!text.contains("isSelected"))
    }

    @Test func theDatabaseNeitherStoresNorReturnsIt() throws {
        let database = try LocalDatabase(for: [Sketch.self], file: nil)
        try database.transaction { $0.insert(sketch) }
        #expect(try database.row("1").value == ["id": "1", "title": "T"])
        let fetched = try #require(try database.fetch(Sketch.self, id: "1"))
        #expect(fetched == sketch)
        #expect(fetched.isSelected == nil)
        #expect(fetched.cache == nil)
    }
}
