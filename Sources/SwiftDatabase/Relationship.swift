import CSQLite
public import Versioning

/// Makes a property a read-only relationship to other values, each link held by an ``AnyReference`` row rather than
/// inside the holder's JSON.
///
/// ```swift
/// struct Folder: Codable, Identifiable {
///     var id: String
///     @Relationship(.oneToMany(inverse: "folder", deleteRule: .cascade)) var notes: [Reference<Note>]
/// }
///
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Relationship(.manyToOne(inverse: "notes")) var folder: Reference<Folder>?
///     @Relationship(.manyToMany(inverse: "notes")) var tags: [Reference<Tag>]
///     @Relationship var related: [Reference<Note>]
/// }
///
/// struct Tag: Codable, Identifiable {
///     var id: Int
///     @Relationship(.manyToMany(inverse: "tags")) var notes: [Reference<Note>]
/// }
///
/// note.tags.map(\.id)  // [Tag.ID], in the order they were linked
/// note.folder?.id      // Folder.ID
/// ```
///
/// The property is `[Reference<Target>]` for many values or `Reference<Target>?` for one, and has no initial value:
/// it is empty until the database fills it.
///
/// `kind` says which relationship the property is one side of and names the property on the target that is the other,
/// and the compiler checks it against the property: `.oneToMany` and `.manyToMany` hold many, `.oneToOne` and
/// `.manyToOne` hold one. When the database opens, the named property must point back, declare the mirror kind
/// (`.oneToMany` with `.manyToOne`, the others with themselves) and name this property in turn, or the database refuses
/// to open. A property may name itself, such as `@Relationship(.manyToMany(inverse: "friends")) var friends`, whose
/// links are the same from either end. Without a kind, the property is a pointer its target knows nothing of, such as
/// `Note.related`.
///
/// Only `.oneToOne` and `.oneToMany` take a delete rule, since only there each target belongs to one holder.
///
/// The macro stores the property privately as `_notes`, whose type carries the relationship, so it survives decoding
/// and the holder's schema records it under `_notes`, such as `{"x-relationship": "Folder.notes: [Reference<Note>]",
/// "x-kind": "oneToMany", "x-inverse": "folder", "x-delete-rule": "cascade"}`. It is never encoded, so the holder's
/// JSON and a server never see it.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Relationship(_ kind: Relationship.Kind? = nil) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// The relationship types `@Relationship` uses.
public enum Relationship {
    /// What deleting a value does to the values its relationship points at, named as SwiftData names it.
    public enum DeleteRule: String, Hashable, Sendable {
        /// The links are deleted, so the targets simply lose their reference back. The default, and what happens to
        /// every link of a deleted value anyway.
        case nullify
        /// The links and the targets are deleted, and each target's own rules follow.
        case cascade
    }

    /// Which side of which relationship a property is, and the property on its target that is the other side, as
    /// `@Relationship(.oneToMany(inverse: "folder"))` declares it.
    ///
    /// Only the kinds where each target belongs to one holder, `.oneToOne` and `.oneToMany`, take a delete rule. The
    /// others have none to take: deleting a `.manyToOne` holder would delete the one it belongs to and every sibling,
    /// and a `.manyToMany` holder shares its targets.
    public enum Kind: Hashable, Sendable {
        /// Each side holds one value, such as `Person.passport` and `Passport.owner`.
        case oneToOne(inverse: String, deleteRule: DeleteRule = .nullify)
        /// The holder holds many values, each holding it alone, such as `Folder.notes`.
        case oneToMany(inverse: String, deleteRule: DeleteRule = .nullify)
        /// The holder is one of many values held by its target, such as `Note.folder`.
        case manyToOne(inverse: String)
        /// Each side holds many values, such as `Note.tags` and `Tag.notes`.
        case manyToMany(inverse: String)

        /// The kind's name, such as `"oneToMany"`.
        var name: String {
            switch self {
            case .oneToOne: "oneToOne"
            case .oneToMany: "oneToMany"
            case .manyToOne: "manyToOne"
            case .manyToMany: "manyToMany"
            }
        }

        /// The property on the target that is the other side, such as `"folder"`.
        var inverse: String {
            switch self {
            case .oneToOne(let inverse, _), .oneToMany(let inverse, _), .manyToOne(let inverse), .manyToMany(let inverse): inverse
            }
        }

        /// What deleting the holder does to its targets.
        var deleteRule: DeleteRule {
            switch self {
            case .oneToOne(_, let deleteRule), .oneToMany(_, let deleteRule): deleteRule
            case .manyToOne, .manyToMany: .nullify
            }
        }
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
    /// The relationship the property is one side of, or `nil` for a pointer.
    static var kind: Relationship.Kind? { get }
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
/// `"Note.tags: [Reference<Tag>]"` or `"Note.folder: Reference<Folder>?"`, then `x-kind` and `x-inverse` unless it is
/// a pointer, and `x-delete-rule` when it is not `nullify`.
extension _RelationshipStorage: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        let reference: String = "Reference<\(String(describing: Description.Target.self))>"
        let property: String = "\(String(describing: Description.Holder.self)).\(Description.name)"
        var annotations: Set<JSONAnnotation> = [
            .keyword("relationship", values: ["\(property): \(Description.isMany ? "[\(reference)]" : reference + "?")"]),
        ]
        if let kind = Description.kind {
            annotations.insert(.keyword("kind", values: [kind.name]))
            annotations.insert(.keyword("inverse", values: [kind.inverse]))
            if kind.deleteRule != .nullify {
                annotations.insert(.keyword("delete-rule", values: [kind.deleteRule.rawValue]))
            }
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
    /// Each type's `@Relationship` properties paired from the schemas, keyed by path, such as `"Note.tags"`: the type
    /// it points at, the property there that is its other side, such as `"notes"`, and the kind of relationship its
    /// links belong to.
    ///
    /// A property with a kind pairs with the inverse it names, which must point back, declare the mirror kind
    /// (`.oneToOne` with `.oneToOne`, `.oneToMany` with `.manyToOne`, and `.manyToMany` with `.manyToMany`) and name it
    /// in turn. A property may name itself, such as `Person.friends`. A property without a kind is a pointer, `toOne` or
    /// `toMany`, with no inverse.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` for a relationship below a type's top level, which no link can
    ///   name, and for an inverse that is missing, points elsewhere, has another kind or names another property.
    func relationships() throws(DatabaseError) -> [String: (target: String, inverse: String?, relationship: AnyReference.Relationship)] {
        // Every top-level relationship, read from its `x-relationship`, such as "Note.tags: [Reference<Tag>]", its
        // `x-kind`, such as "manyToMany", and its `x-inverse`, such as "notes", which a pointer has neither of.
        var properties: [(holder: String, name: String, target: String, isMany: Bool, kind: String?, inverse: String?)] = []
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
                        var kind: String?
                        var inverse: String?
                        for annotation in property.annotations {
                            if case .keyword("kind", let kinds) = annotation { kind = kinds.first }
                            if case .keyword("inverse", let inverses) = annotation { inverse = inverses.first }
                        }
                        if declared.hasPrefix("[Reference<") && declared.hasSuffix(">]") {
                            properties.append((type, name, String(declared.dropFirst(11).dropLast(2)), true, kind, inverse))
                        } else if declared.hasPrefix("Reference<") && declared.hasSuffix(">?") {
                            properties.append((type, name, String(declared.dropFirst(10).dropLast(2)), false, kind, inverse))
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

        // In path order, so that of two sides refused for the same mistake, the first is always the one named.
        properties.sort { ($0.holder, $0.name) < ($1.holder, $1.name) }
        var relationships: [String: (target: String, inverse: String?, relationship: AnyReference.Relationship)] = [:]
        for property in properties {
            let path: String = "\(property.holder).\(property.name)"
            guard let kind = property.kind, let inverse = property.inverse else {
                relationships[path] = (property.target, nil, property.isMany ? .toMany : .toOne)
                continue
            }
            // The side the property names must point back, declare the mirror kind and name it in turn.
            let named: String = "\(property.target).\(inverse)"
            let mirror: String = switch kind {
            case "oneToMany": "manyToOne"
            case "manyToOne": "oneToMany"
            default: kind
            }
            guard let other = properties.first(where: { $0.holder == property.target && $0.name == inverse }) else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) names \(named) as its inverse, but \(property.target) has no such relationship.")
            }
            guard other.target == property.holder else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) names \(named) as its inverse, but \(named) points at \(other.target), not \(property.holder).")
            }
            guard other.kind == mirror else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) is \(kind), so its inverse \(named) must be \(mirror), but it is \(other.kind ?? "a pointer").")
            }
            guard other.inverse == property.name else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) names \(named) as its inverse, but \(named) names \(property.holder).\(other.inverse ?? "") instead.")
            }
            let relationship: AnyReference.Relationship = switch kind {
            case "oneToOne": .oneToOne
            case "manyToMany": .manyToMany
            default: .oneToMany
            }
            relationships[path] = (property.target, inverse, relationship)
        }
        return relationships
    }
}
