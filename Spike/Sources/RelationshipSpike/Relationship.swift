import SwiftUI

/// Stand-in for the database context: children per holder id.
@MainActor public final class RelationshipContext {
    public var children: [String: [any Sendable]] = [:]
    public init() {}
}

extension EnvironmentValues {
    @Entry public var relationshipContext: RelationshipContext? = nil
}

/// The spike: a DynamicProperty stored on a plain Codable, Sendable model struct.
@propertyWrapper
public struct Relationship<Child: Codable & Sendable>: Sendable {
    public enum DeleteAction: String, Codable, Sendable { case nullify, cascade }

    public let deleteAction: DeleteAction
    /// The holder's id, which the wrapper cannot learn from its enclosing struct.
    public private(set) var holder: String?
    @Environment(\.relationshipContext) private var context: RelationshipContext?

    public init(deleteAction: DeleteAction = .nullify) {
        self.deleteAction = deleteAction
    }

    public var wrappedValue: [Child] {
        guard let holder, let context else { return [] }
        return MainActor.assumeIsolated { context.children[holder]?.compactMap { $0 as? Child } ?? [] }
    }

    public var projectedValue: Self { self }

    public func held(by id: String) -> Self {
        var copy: Self = self
        copy.holder = id
        return copy
    }
}

extension Relationship: DynamicProperty {}

extension Relationship: Codable {
    public init(from decoder: any Decoder) throws {
        self.init()
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode([String]())
    }
}
