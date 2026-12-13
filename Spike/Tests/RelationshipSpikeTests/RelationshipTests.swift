import Foundation
import SwiftUI
import Testing
import RelationshipSpike

struct Child: Codable, Sendable, Identifiable, Equatable {
    var id: String
}

struct Record: Codable, Sendable, Identifiable {
    var id: String
    @Relationships(deleteAction: .cascade) var children: [Child]
}

/// The view side spelled through a generic typealias, so these tests run whatever the clash check finds.
typealias Live<Child: Codable & Sendable> = Relationships<Child>

@MainActor final class Seen {
    var counts: [Int] = []
}

struct ChildList: View {
    @Live<Child> var children: [Child]
    let seen: Seen

    init(record: Record, seen: Seen) {
        _children = record.$children
        self.seen = seen
    }

    var body: some View {
        let _ = seen.counts.append($children.count)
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
    let decoded: Record = try await Task.detached { try JSONDecoder().decode(Record.self, from: data) }.value
    #expect(decoded.$children.deleteAction == .cascade)
    #expect(decoded.$children.holder == "r1")
}

@MainActor @Test func aliveOnlyInsideAView() {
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

/// No attribute at all: the wrapper type stored as a plain `let`, handed over by the memberwise init.
struct PlainChildList: View {
    let children: Relationships<Child>
    let seen: Seen

    var body: some View {
        let _ = seen.counts.append(children.count)
        ForEach(children) { Text($0.id) }
    }
}

@MainActor @Test func aliveAsAPlainStoredProperty() {
    let context = RelationshipContext()
    context.children["r1"] = [Child(id: "a"), Child(id: "b")]
    let seen = Seen()
    let record = Record(id: "r1")
    _ = ImageRenderer(content: PlainChildList(children: record.$children, seen: seen).environment(\.relationshipContext, context)).cgImage
    print("plain let seen:", seen.counts)
    #expect(seen.counts.last == 2)
}
