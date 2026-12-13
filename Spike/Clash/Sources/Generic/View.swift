import SwiftUI
import RelationshipSpike

struct Child: Codable, Sendable, Identifiable {
    var id: String
}

struct Record: Codable, Sendable, Identifiable {
    var id: String
    @Relationships(deleteAction: .cascade) var children: [Child]
}

struct ChildList: View {
    @Relationships<Child> var children: [Child]

    init(record: Record) {
        _children = record.$children
    }

    var body: some View {
        ForEach($children) { Text($0.id) }
    }
}
