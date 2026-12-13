import Foundation
import SwiftUI
import Testing
import RelationshipSpike
import Versioning

struct Child: Codable, Sendable, Identifiable, Equatable {
    var id: String
}

struct Record: Codable, Sendable, Identifiable {
    var id: String
    @Relationships(deleteAction: .cascade) var children: [Child]
}

@MainActor final class Seen {
    var counts: [Int] = []
}

/// The same attribute as the model, bare.
struct ChildList: View {
    @Relationships var children: [Child]
    let seen: Seen

    init(record: Record, seen: Seen) {
        _children = record.$children
        self.seen = seen
    }

    var body: some View {
        let _ = seen.counts.append(children.count)
        ForEach($children) { Text($0.id) }
    }
}

@Test func outsideSwiftUIIsEmptyAndDescribed() {
    let record = Record(id: "r1")
    #expect(record.children.isEmpty)
    #expect(record.$children.deleteAction == .cascade)
    #expect(record.$children.holder == "r1")
    #expect(record.$children.name == "children")
    #expect(record.$children.isEmpty)
}

@Test func decodedOffMainActorKeepsEverything() async throws {
    let data: Data = try JSONEncoder().encode(Record(id: "r1"))
    print("encoded:", String(decoding: data, as: UTF8.self))
    #expect(String(decoding: data, as: UTF8.self) == #"{"id":"r1"}"#)
    let decoded: Record = try await Task.detached { try JSONDecoder().decode(Record.self, from: data) }.value
    #expect(decoded.$children.deleteAction == .cascade)
    #expect(decoded.$children.holder == "r1")
}

@MainActor @Test func aliveInAViewWithTheSameAttribute() {
    let context = RelationshipContext()
    context.children["r1"] = [Child(id: "a"), Child(id: "b"), Child(id: "c")]
    let seen = Seen()
    _ = ImageRenderer(content: ChildList(record: Record(id: "r1"), seen: seen).environment(\.relationshipContext, context)).cgImage
    print("seen with context:", seen.counts)
    #expect(seen.counts.last == 3)

    let none = Seen()
    _ = ImageRenderer(content: ChildList(record: Record(id: "r1"), seen: none)).cgImage
    print("seen without context:", none.counts)
    #expect(none.counts.last == 0)
}

@Test func schemaReadsTheRuleFromTheType() throws {
    let schema: String = try JSONSchema(for: Record.self).description
    print("schema:", schema)
    #expect(schema.contains(#""x-delete-rule":"cascade""#))
    #expect(schema.contains("Record.children: Relationships<Child>"))
}
