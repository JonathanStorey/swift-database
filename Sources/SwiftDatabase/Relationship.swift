public import Versioning

/// Makes a property a read-only relationship to other values, each link held by an ``AnyReference`` row rather than
/// inside the holder's JSON.
///
/// ```swift
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Relationship(deleteRule: .cascade, inverse: \Tag.notes) var tags: [Reference<Tag>]
///     @Relationship var folder: Reference<Folder>?
/// }
///
/// note.tags.map(\.id)  // [Tag.ID], in the order they were linked
/// note.folder?.id      // Folder.ID
/// ```
///
/// The property is `[Reference<Target>]` for many values or `Reference<Target>?` for one, and has no initial value:
/// it is empty until the database fills it. `inverse` names the target's property pointing back, which the compiler
/// checks exists and points at the holder; without it, the property is a one-sided pointer. Only one side names the
/// inverse, as in SwiftData: naming it on both makes each macro wait on the other. `deleteRule` says what deleting the
/// holder does to its targets.
///
/// The macro stores the property privately as `_tags`, whose type carries the relationship, so it survives decoding
/// and the holder's schema records it under `_tags`, such as `{"x-references": "Tag", "x-inverse": "notes",
/// "x-delete-rule": "cascade"}`. It is never encoded, so the holder's JSON and a server never see it.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Relationship(deleteRule: Relationship.DeleteRule = .nullify, inverse: AnyKeyPath? = nil) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// Makes a property a read-only relationship that is its own inverse, so a link reads from both ends the same way.
///
/// ```swift
/// struct Person: Codable, Identifiable {
///     var id: String
///     @Relationship(isSymmetric: true) var friends: [Reference<Person>]
///     @Relationship(isSymmetric: true) var spouse: Reference<Person>?
/// }
/// ```
///
/// Linking Ann to Ben puts Ben in Ann's `friends` and Ann in Ben's. Naming the property as its own inverse,
/// `inverse: \Person.friends`, would make the macro wait on itself, so `isSymmetric` says it instead, and the compiler
/// checks the property points at its own type. `isSymmetric: false` is a one-sided pointer, as `@Relationship` alone is.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Relationship(deleteRule: Relationship.DeleteRule = .nullify, isSymmetric: Bool) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// The relationship types `@Relationship` uses, named as SwiftData's `Schema.Relationship` names them.
public enum Relationship {
    /// What deleting a value does to the values its relationship points at.
    public enum DeleteRule: String, Hashable, Sendable {
        /// The links are deleted, so the targets simply lose their reference back. The default.
        case nullify
        /// The links and the targets are deleted, and each target's own rules follow.
        case cascade
    }
}

/// A relationship property as `@Relationship` describes it, in a type the macro writes for each property.
///
/// Its members are static, so the description survives decoding, which rebuilds the holder's stored values.
public protocol _RelationshipDescription {
    /// The type the property points at.
    associatedtype Target: Identifiable where Target.ID: Decodable
    /// The property's name, such as `"tags"`.
    static var name: String { get }
    /// Whether the property holds many values.
    static var isMany: Bool { get }
    /// The target's property pointing back, such as `"notes"`, or `nil` for a one-sided pointer.
    static var inverse: String? { get }
    /// What deleting the holder does to its targets.
    static var deleteRule: Relationship.DeleteRule { get }
}

/// The stored side of a `@Relationship` property: its references, in the order they were linked.
public struct _RelationshipStorage<Description: _RelationshipDescription>: Hashable, Sendable {
    /// The references, in the order they were linked.
    public let references: [Reference<Description.Target>]

    /// No references.
    public init() {
        references = []
    }

    /// `references`, in the order they were linked.
    init(_ references: [Reference<Description.Target>]) {
        self.references = references.sorted()
    }
}

extension _RelationshipStorage: Codable {
    /// Always empty, whatever the decoder holds.
    public init(from decoder: any Decoder) throws {
        self.init()
    }

    /// Writes `null`. A keyed container leaves the property out instead.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

/// The holder's schema records the relationship: `x-references` or `x-reference` with the target's type name, then
/// `x-inverse` with the target's property pointing back and `x-delete-rule` when it is not `nullify`.
extension _RelationshipStorage: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        var annotations: Set<JSONAnnotation> = [
            .keyword(Description.isMany ? "references" : "reference", values: [String(describing: Description.Target.self)]),
        ]
        if let inverse = Description.inverse {
            annotations.insert(.keyword("inverse", values: [inverse]))
        }
        if Description.deleteRule != .nullify {
            annotations.insert(.keyword("delete-rule", values: [Description.deleteRule.rawValue]))
        }
        return annotations
    }
}

// Synthesized `Codable` calls these instead of the generic methods, so a relationship is never read or written.
extension KeyedDecodingContainer {
    /// No references. The key is read as optional only so that recording a schema sees the property and its
    /// annotations, and nothing is read from it, so the property is empty whatever the key holds.
    public func decode<Description>(_ type: _RelationshipStorage<Description>.Type, forKey key: Key) throws -> _RelationshipStorage<Description> {
        try decodeIfPresent(type, forKey: key) ?? _RelationshipStorage()
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Description>(_ value: _RelationshipStorage<Description>, forKey key: Key) throws {}
}

/// Compiles only when `inverse` points back at `holder` as many values. `@Relationship` calls it to check its inverse.
public func _relationshipInverse<Holder, Target>(_ inverse: KeyPath<Target, [Reference<Holder>]>, of holder: Holder.Type) {}

/// Compiles only when `inverse` points back at `holder` as one value. `@Relationship` calls it to check its inverse.
public func _relationshipInverse<Holder, Target>(_ inverse: KeyPath<Target, Reference<Holder>?>, of holder: Holder.Type) {}
