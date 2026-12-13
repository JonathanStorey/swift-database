import SwiftUI

/// Stand-in for the database context: children per holder id.
@MainActor public final class RelationshipContext {
    public var children: [String: [any Sendable]] = [:]
    public init() {}
}

extension EnvironmentValues {
    @Entry public var relationshipContext: RelationshipContext? = nil
}

public enum DeleteAction: String, Codable, Sendable { case nullify, cascade }

/// On a model property: makes it always empty and adds `$name`, the live collection's address.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(`$`))
public macro Relationships(deleteAction: DeleteAction = .nullify) =
    #externalMacro(module: "RelationshipSpikeMacros", type: "RelationshipsMacro")

/// The spike: inert inside a model, alive once a view stores it.
@propertyWrapper
public struct Relationships<Child: Codable & Sendable>: Sendable, RandomAccessCollection {
    public let deleteAction: DeleteAction
    /// The holder's id and the property's name, which the macro supplies.
    public let holder: String?
    public let name: String?
    @Environment(\.relationshipContext) private var context: RelationshipContext?

    public init(deleteAction: DeleteAction = .nullify, holder: String? = nil, name: String? = nil) {
        self.deleteAction = deleteAction
        self.holder = holder
        self.name = name
    }

    public var wrappedValue: [Child] {
        guard let holder, let context else { return [] }
        return MainActor.assumeIsolated { context.children[holder]?.compactMap { $0 as? Child } ?? [] }
    }

    public var projectedValue: Self { self }

    public var startIndex: Int { 0 }
    public var endIndex: Int { wrappedValue.count }
    public subscript(position: Int) -> Child { wrappedValue[position] }
}

extension Relationships: DynamicProperty {}
