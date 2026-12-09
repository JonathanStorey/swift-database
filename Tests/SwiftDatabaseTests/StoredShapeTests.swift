import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// Shapes the schema recorder cannot fill with placeholders alone: an enum with associated values and a raw-value enum
/// whose placeholder is no case, each listing its cases with `CaseIterable`, and a dictionary keyed by `Int`.
struct StoredShapeTests {
    enum Shape: Codable, Hashable, CaseIterable {
        case circle(radius: Double)
        case square(side: Double)
        static var allCases: [Shape] { [.circle(radius: 0), .square(side: 0)] }
    }

    enum Mood: String, Codable, CaseIterable {
        case calm, busy
    }

    /// An enum that does not list its cases, which its default cannot stand in for.
    enum Unlisted: Codable, JSONDefaultable {
        case circle(radius: Double)
        static var defaultValue: Unlisted { .circle(radius: 1) }
    }

    struct Sketch: Codable, Identifiable {
        var id: String
        var shape: Unlisted
    }

    struct Drawing: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        var shape: Shape
        var shapes: [Shape]
        var mood: Mood
        var layers: [Int: String]
    }

    let drawing = Drawing(id: "1", title: "A", shape: .square(side: 2), shapes: [.circle(radius: 3)], mood: .busy,
                          layers: [1: "Paper", 2: "Ink"])

    @Test func eachShapeIsStoredAndReadBack() throws {
        let database = try TaggedDatabase(for: [Drawing.self], file: nil)
        try database.transaction { $0.insert(drawing) }
        #expect(try database.fetch(Drawing.self, id: "1") == drawing)
        #expect(try database.fetch(Drawing.self, where: #Predicate { $0.title == "A" }).map(\.id) == ["1"])

        // A listed enum has a place in the stored JSON that SQLite can find.
        let busy: Mood = .busy
        #expect(try database.fetch(Drawing.self, where: #Predicate { $0.mood == busy }).map(\.id) == ["1"])
    }

    @Test func anEnumThatDoesNotListItsCasesRefusesToOpen() {
        #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Sketch.self], file: nil) }
    }

    @MainActor @Test func aContextSavesThemAndMergesEachKey() throws {
        let database = try TaggedDatabase(for: [Drawing.self], file: nil)
        try database.transaction { $0.insert(drawing) }
        let context = TaggedDatabase.Context(database)
        var ours: Drawing = drawing
        ours.shape = .square(side: 5)
        ours.layers[3] = "Top"
        try context.insert(ours)

        // The database changes keys under the context, which keeps its own where both changed one, such as the shape,
        // which conflicts whole.
        var theirs: Drawing = drawing
        theirs.title = "B"
        theirs.shape = .circle(radius: 9)
        theirs.mood = .calm
        theirs.layers[1] = "Card"
        try database.transaction { $0.insert(theirs) }
        try context.save()

        let saved: Drawing? = try database.fetch(Drawing.self, id: "1")
        #expect(saved == Drawing(id: "1", title: "B", shape: .square(side: 5), shapes: [.circle(radius: 3)], mood: .calm,
                                 layers: [1: "Card", 2: "Ink", 3: "Top"]))
    }

    @Test func aServerEditMergesWithUnsyncedChanges() throws {
        let database = try TaggedDatabase(for: [Drawing.self], file: nil)
        var ours: Drawing = drawing
        ours.shapes.append(.square(side: 4))
        ours.layers[2] = "Pencil"
        try database.seed(synced: JSONRepresentation(drawing).text, local: JSONRepresentation(ours).text, type: "Drawing")

        var theirs: Drawing = drawing
        theirs.shape = .circle(radius: 9)
        theirs.layers[4] = "Glaze"
        try database.save(server: [serverRow("1", type: "Drawing", json: Data(JSONRepresentation(theirs).text.utf8), tag: "01")])

        #expect(try database.fetch(Drawing.self, id: "1") == Drawing(
            id: "1", title: "A", shape: .circle(radius: 9), shapes: [.circle(radius: 3), .square(side: 4)], mood: .busy,
            layers: [1: "Paper", 2: "Pencil", 4: "Glaze"]
        ))
    }
}
