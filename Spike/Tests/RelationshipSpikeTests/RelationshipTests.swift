import Foundation
import SwiftUI
import Testing
@testable import RelationshipSpike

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

struct ChildList: View {
    @Relationships<Child> var children: [Child]
    let seen: Seen

    init(record: Record, seen: Seen) {
        _children = record.$children.held(by: record.id)
        self.seen = seen
    }

    var body: some View {
        let _ = seen.counts.append(children.count)
        Text("\(children.count)")
    }
}

@Test func outsideSwiftUIIsEmptyAndDescribed() {
    let record = Record(id: "r1")
    #expect(record.children.isEmpty)
    #expect(record.$children.deleteAction == .cascade)
    #expect(record.$children.held(by: "r1").wrappedValue.isEmpty)
}

@Test func decodedOffMainActorLosesArguments() async throws {
    let data: Data = try JSONEncoder().encode(Record(id: "r1"))
    print("encoded:", String(decoding: data, as: UTF8.self))
    let decoded: Record = try await Task.detached { try JSONDecoder().decode(Record.self, from: data) }.value
    #expect(decoded.$children.deleteAction == .nullify)
}

@MainActor @Test func aliveOnlyInsideAView() {
    let context = RelationshipContext()
    context.children["r1"] = [Child(id: "a"), Child(id: "b")]
    let seen = Seen()
    let renderer = ImageRenderer(content: ChildList(record: Record(id: "r1"), seen: seen).environment(\.relationshipContext, context))
    _ = renderer.cgImage
    print("seen with context:", seen.counts)
    #expect(seen.counts.last == 2)

    let none = Seen()
    _ = ImageRenderer(content: ChildList(record: Record(id: "r1"), seen: none)).cgImage
    print("seen without context:", none.counts)
    #expect(none.counts.last == 0)
}

struct ChildCollection: View {
    @Relationships<Child> var children: [Child]
    let seen: Seen

    init(record: Record, seen: Seen) {
        _children = record.$children.held(by: record.id)
        self.seen = seen
    }

    var body: some View {
        let _ = seen.counts.append($children.count)
        ForEach($children) { Text($0.id) }
    }
}

@MainActor @Test func projectedValueIsTheCollection() {
    let context = RelationshipContext()
    context.children["r1"] = [Child(id: "a"), Child(id: "b"), Child(id: "c")]
    let seen = Seen()
    _ = ImageRenderer(content: ChildCollection(record: Record(id: "r1"), seen: seen).environment(\.relationshipContext, context)).cgImage
    print("collection seen:", seen.counts)
    #expect(seen.counts.last == 3)
}
