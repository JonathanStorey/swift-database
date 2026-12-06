import CSQLite
public import Versioning

/// Makes a property a read-only relationship to other values, each link held by an ``AnyReference`` row rather than
/// inside the holder's JSON.
///
/// ```swift
/// struct Folder: Codable, Identifiable {
///     var id: String
///     @Relationship(deleteRule: .cascade) var notes: [Reference<Note>]
/// }
///
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Relationship var folder: Reference<Folder>?
///     @Relationship var tags: [Reference<Tag>]
/// }
///
/// struct Tag: Codable, Identifiable {
///     var id: Int
///     @Relationship var notes: [Reference<Note>]
/// }
///
/// note.tags.map(\.id)  // [Tag.ID], in the order they were linked
/// note.folder?.id      // Folder.ID
/// ```
///
/// The property is `[Reference<Target>]` for many values or `Reference<Target>?` for one, and has no initial value:
/// it is empty until the database fills it. `deleteRule` says what deleting the holder does to its targets, and only
/// a holder that owns its targets can cascade, as ``Relationship/DeleteRule/cascade`` says.
///
/// The database pairs relationships itself when it opens, from the types alone. Two types that point at each other
/// with exactly one property each are the two sides of one relationship, such as `Note.tags` and `Tag.notes`. A
/// property whose target points nothing back is a one-sided pointer, and a type may hold several of those to one
/// target. A type with one property pointing at its own type, such as `friends`, is its own inverse. Two properties
/// on one side of a pair, such as a folder's `parent` and `children`, cannot be told apart, so the database refuses
/// to open.
///
/// The macro stores the property privately as `_tags`, whose type carries the relationship, so it survives decoding
/// and the holder's schema records it under `_tags`, such as `{"x-relationship": "Note.tags: [Reference<Tag>]"}`, with
/// `"x-delete-rule": "cascade"` beside it when it cascades. It is never encoded, so the holder's JSON and a server
/// never see it.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Relationship(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// The relationship types `@Relationship` uses, named as SwiftData's `Schema.Relationship` names them.
public enum Relationship {
    /// What deleting a value does to the values its relationship points at.
    public enum DeleteRule: String, Hashable, Sendable {
        /// The links are deleted, so the targets simply lose their reference back. The default, and what happens to
        /// every link of a deleted value anyway.
        case nullify
        /// The links and the targets are deleted, and each target's own rules follow.
        ///
        /// Only a holder that owns its targets can cascade: a pointer, either side of a `oneToOne`, or the one side
        /// of a `oneToMany`, such as `Folder.notes`. On a `manyToMany`, such as `Note.tags`, the targets are shared,
        /// and on the many side of a `oneToMany`, such as `Note.folder`, deleting one note would delete the folder
        /// and every other note in it, so the database refuses to open.
        case cascade
    }
}

/// A relationship property as `@Relationship` describes it, in a type the macro writes for each property.
///
/// Its members are static, so the description survives decoding, which rebuilds the holder's stored values.
public protocol _RelationshipDescription {
    /// The type holding the property.
    associatedtype Holder
    /// The type the property points at.
    associatedtype Target: Identifiable where Target.ID: Decodable
    /// The property's name, such as `"tags"`.
    static var name: String { get }
    /// Whether the property holds many values.
    static var isMany: Bool { get }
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

/// The holder's schema records the relationship as `x-relationship`, the property as Swift declares it, such as
/// `"Note.tags: [Reference<Tag>]"` or `"Note.folder: Reference<Folder>?"`, then `x-delete-rule` when it is not
/// `nullify`.
extension _RelationshipStorage: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        let reference: String = "Reference<\(String(describing: Description.Target.self))>"
        let property: String = "\(String(describing: Description.Holder.self)).\(Description.name)"
        var annotations: Set<JSONAnnotation> = [
            .keyword("relationship", values: ["\(property): \(Description.isMany ? "[\(reference)]" : reference + "?")"]),
        ]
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

extension [String: JSONSchema] {
    /// Each type's `@Relationship` properties paired from the schemas alone, keyed by path, such as `"Note.tags"`:
    /// the type it points at, the property there pointing back, such as `"notes"`, and the kind of relationship.
    ///
    /// Two types that point at each other with exactly one property each pair those two, by their shapes: one and one
    /// is `oneToOne`, one and many is `oneToMany`, and many and many is `manyToMany`. A type with exactly one property
    /// pointing at its own type pairs it with itself. A property whose target points nothing back is a pointer,
    /// `toOne` or `toMany`, with no inverse, and a type may hold several of those to one target.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` for a relationship below a type's top level, which no link can
    ///   name, for two types, or one type and itself, that point at each other with more than one property on a
    ///   side, which cannot be told apart, and for a cascade from a holder that does not own its targets: on a
    ///   `manyToMany` or the many side of a `oneToMany`.
    func relationships() throws(DatabaseError) -> [String: (target: String, inverse: String?, relationship: AnyReference.Relationship)] {
        // Every top-level relationship, read from its `x-relationship`, such as "Note.tags: [Reference<Tag>]", and
        // whether its `x-delete-rule` cascades.
        var properties: [(holder: String, name: String, target: String, isMany: Bool, cascades: Bool)] = []
        for (type, schema) in self {
            var count: Int = 0
            if case .object(let object, _) = schema {
                for (_, property) in object {
                    for case .keyword("relationship", let values) in property.annotations {
                        let parts: [Substring] = values.first?.split(separator: ": ", maxSplits: 1) ?? []
                        guard parts.count == 2, parts[0].hasPrefix(type + ".") else {
                            throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) has a relationship it cannot describe: \(values).")
                        }
                        let name: String = String(parts[0].dropFirst(type.count + 1))
                        let declared: Substring = parts[1]
                        var cascades: Bool = false
                        for case .keyword("delete-rule", let rules) in property.annotations {
                            cascades = rules.contains(Relationship.DeleteRule.cascade.rawValue)
                        }
                        if declared.hasPrefix("[Reference<") && declared.hasSuffix(">]") {
                            properties.append((type, name, String(declared.dropFirst(11).dropLast(2)), true, cascades))
                        } else if declared.hasPrefix("Reference<") && declared.hasSuffix(">?") {
                            properties.append((type, name, String(declared.dropFirst(10).dropLast(2)), false, cascades))
                        } else {
                            throw DatabaseError(code: SQLITE_MISUSE, message: "\(type).\(name) is a relationship of an unknown shape: \(declared).")
                        }
                        count += 1
                    }
                }
            }
            guard schema.json.count(of: "x-relationship") == count else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) has a @Relationship below its top level. Only a top-level property can hold one.")
            }
        }

        var relationships: [String: (target: String, inverse: String?, relationship: AnyReference.Relationship)] = [:]
        for property in properties {
            // The properties on each side between the holder and its target. For a type pointing at itself, both
            // sides are the same properties.
            let forth = properties.filter { $0.holder == property.holder && $0.target == property.target }
            let back = properties.filter { $0.holder == property.target && $0.target == property.holder }
            let path: String = "\(property.holder).\(property.name)"
            if back.isEmpty {
                relationships[path] = (property.target, nil, property.isMany ? .toMany : .toOne)
            } else if forth.count == 1, back.count == 1, let inverse = back.first {
                let relationship: AnyReference.Relationship = switch (property.isMany, inverse.isMany) {
                case (false, false): .oneToOne
                case (true, true): .manyToMany
                default: .oneToMany
                }
                // Only a holder that owns its targets can cascade.
                if property.cascades, relationship == .manyToMany {
                    throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) cascades, but each \(property.target) is shared in a manyToMany, so deleting one \(property.holder) would take it from every other. Only a holder that owns its targets can cascade.")
                }
                if property.cascades, relationship == .oneToMany, !property.isMany {
                    throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) cascades, but \(property.target).\(inverse.name) holds many, so deleting one \(property.holder) would delete its \(property.target) and every other \(property.holder) in it. Only a holder that owns its targets can cascade.")
                }
                relationships[path] = (property.target, inverse.name, relationship)
            } else {
                let names: [String] = Set((forth + back).map { "\($0.holder).\($0.name)" }).sorted()
                let between: String = property.holder == property.target
                    ? "\(property.holder) and itself"
                    : [property.holder, property.target].sorted().joined(separator: " and ")
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(names.joined(separator: ", ")) all point between \(between). Only one property on each side can, so they cannot be paired.")
            }
        }
        return relationships
    }
}
