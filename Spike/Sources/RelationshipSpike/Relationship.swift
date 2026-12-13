import SwiftUI
import Versioning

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
@attached(peer, names: arbitrary)
public macro Relationships(deleteAction: DeleteAction = .nullify) =
    #externalMacro(module: "RelationshipSpikeMacros", type: "RelationshipsMacro")

/// The spike: inert inside a model, alive once a view stores it.
@propertyWrapper
public struct Relationships<Child: Codable & Sendable>: Sendable, RandomAccessCollection {
    public private(set) var deleteAction: DeleteAction
    /// The holder's id and the property's name, which the macro supplies.
    public private(set) var holder: String?
    public private(set) var name: String?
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

extension Relationships {
    /// In a model: these relationships stamped with the model's id, the property's name and, when the attribute
    /// names one, its rule, all of which survive decoding because the macro writes them in the getter.
    public func held<Holder: Identifiable, Description: RelationshipDescription>(by holder: Holder, as description: Description.Type) -> Self {
        var held: Self = self
        held.holder = String(describing: holder.id)
        held.name = Description.name
        held.deleteAction = Description.deleteAction
        return held
    }

    /// In a View: these relationships as they were handed in.
    public func held<Holder: View, Description: RelationshipDescription>(by holder: Holder, as description: Description.Type) -> Self {
        self
    }
}

extension Relationships: Codable {
    public init(from decoder: any Decoder) throws { self.init() }
    public func encode(to encoder: any Encoder) throws {}
}

extension KeyedDecodingContainer {
    /// A model's `_children` storage reads nothing, so its JSON has no key for it.
    public func decode<Child>(_ type: Relationships<Child>.Type, forKey key: Key) throws -> Relationships<Child> {
        Relationships<Child>()
    }
}

extension KeyedEncodingContainer {
    /// A model's `_children` storage writes nothing.
    public mutating func encode<Child>(_ value: Relationships<Child>, forKey key: Key) throws {}
}

/// One `@Relationships` property as the macro describes it, in static members, so the database reads it from the type.
public protocol RelationshipDescription {
    associatedtype Holder
    associatedtype Target
    static var name: String { get }
    static var deleteAction: DeleteAction { get }
}

/// A zero-size stored marker beside the storage, whose type carries the description into the holder's schema.
public struct _Relationship<Description: RelationshipDescription>: Codable, Sendable, JSONAnnotatable {
    public init() {}
    public init(from decoder: any Decoder) throws { self.init() }
    public func encode(to encoder: any Encoder) throws {}

    public static var annotations: Set<JSONAnnotation> {
        var annotations: Set<JSONAnnotation> = [
            .keyword("reference", values: ["\(String(describing: Description.Holder.self)).\(Description.name): Relationships<\(String(describing: Description.Target.self))>"]),
        ]
        if Description.deleteAction != .nullify {
            annotations.insert(.keyword("delete-rule", values: [Description.deleteAction.rawValue]))
        }
        return annotations
    }
}

extension KeyedDecodingContainer {
    /// Read as optional first, so recording a schema, which reports every key present, sees the marker's annotations.
    public func decode<Description>(_ type: _Relationship<Description>.Type, forKey key: Key) throws -> _Relationship<Description> {
        (try? decodeIfPresent(type, forKey: key)) ?? _Relationship()
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Description>(_ value: _Relationship<Description>, forKey key: Key) throws {}
}
