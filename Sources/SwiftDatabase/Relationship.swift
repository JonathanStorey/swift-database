import CSQLite
public import Versioning

/// Makes a property a read-only relationship to values of `target`, each link held by an ``Relationship/Reference`` row rather
/// than inside the holder's JSON.
///
/// ```swift
/// struct Folder: Codable, Identifiable {
///     var id: String
///     @Relationship(target: Note.self, deleteRule: .cascade) var notes: [Reference<Note>]
/// }
///
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Relationship(source: \Folder.notes) var folder: Reference<Folder>?
///     @Relationship var tags: [Reference<Tag>]
///     @References var related: [Reference<Note>]
/// }
///
/// struct Tag: Codable, Identifiable {
///     var id: Int
///     @Relationship(source: \Note.tags) var notes: [Reference<Note>]
/// }
///
/// note.tags.map(\.id)  // [Tag.ID], in the order they were linked
/// note.folder?.id      // Folder.ID
/// ```
///
/// The property is `[Reference<Target>]` for many values or `Reference<Target>?` for one, and has no initial value:
/// it is empty until the database fills it.
///
/// A relationship is declared on one side, with or without its `target` spelled out, and answered on the other with
/// ``Relationship(source:)``. Their two shapes decide its kind: many answered by one is one-to-many, one by one is
/// one-to-one, and many by many is many-to-many. A declared relationship must be answered, so that a missing or
/// mistyped other side fails the open. A pointer its target knows nothing of is a ``Reference()`` or ``References()``.
///
/// `deleteRule` says what deleting the holder does, and only the declaring side has one. The database checks it when it
/// opens: `.cascade` needs a source that holds one, so that each target belongs to this holder alone, and `.deny` needs
/// a holder that holds many, or a one-to-one.
///
/// The macro stores the property privately as `_notes`, whose type carries the relationship, so it survives decoding
/// and the holder's schema records it under `_notes`, such as `{"x-relationship": "Folder.notes: [Reference<Note>]",
/// "x-delete-rule": "cascade"}`. It is never encoded, so the holder's JSON and a server never see it.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Relationship(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// Declares a relationship as ``Relationship(deleteRule:)`` does, naming the type it points at, which must be the type
/// in the property's `Reference`, such as `@Relationship(target: Note.self) var notes: [Reference<Note>]`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Relationship<Target: Identifiable & Codable>(target: Target.Type, deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// Makes a property the other side of a relationship declared on its target, such as
/// `@Relationship(source: \Folder.notes) var folder: Reference<Folder>?`.
///
/// `source` is the declaring property, on the type this property points at, and it must target this property's type.
/// On a type pointing at itself, `\Contact.self` makes the property its own other side, so that its links read the same
/// from either end, such as `@Relationship(source: \Contact.self) var friends: [Reference<Contact>]`.
///
/// The schema records it as `x-source`, the declaring property's name, such as `{"x-relationship": "Note.folder:
/// Reference<Folder>?", "x-source": "notes"}`, or `"self"`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Relationship<Root>(source: PartialKeyPath<Root>) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// Makes a property a read-only pointer to one value its target knows nothing of, such as
/// `@Reference var cover: Reference<Photo>?`. Nothing answers it, and deleting the holder only deletes its link.
///
/// The schema records it as `x-reference`, such as `{"x-reference": "Album.cover: Reference<Photo>?"}`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference() = #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// A ``Reference()`` naming the type it points at, which must be the type in the property's `Reference`, such as
/// `@Reference(to: Photo.self) var cover: Reference<Photo>?`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference<Target: Identifiable & Codable>(to: Target.Type) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// Makes a property a read-only list of pointers to values their target knows nothing of, such as
/// `@References var photos: [Reference<Photo>]`, in the order they were linked.
///
/// `deleteRule` is `.nullify` or `.deny`: the macro refuses `.cascade`, since others may point at the same values.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro References(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// A ``References(deleteRule:)`` naming the type it points at, which must be the type in the property's `Reference`,
/// such as `@References(to: Photo.self) var photos: [Reference<Photo>]`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro References<Target: Identifiable & Codable>(to: Target.Type, deleteRule: Relationship.DeleteRule = .nullify) =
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
        /// The holder cannot be deleted while the relationship holds any target.
        case deny
    }
}

extension Relationship {
    /// The kind of relationship a property belongs to, from the shapes of its two sides.
    enum Kind: String, Sendable {
        /// A `@Reference`: it points at one value, and the far side declares nothing.
        case toOne
        /// A `@References`: it points at many values, and the far side declares nothing.
        case toMany
        /// Each side holds one value.
        case oneToOne
        /// One side holds many values, such as `Folder.notes`, and the other one, such as `Note.folder`.
        case oneToMany
        /// Each side holds many values.
        case manyToMany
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
    /// Whether the property is a `@Reference` or `@References`, which nothing answers.
    static var isReference: Bool { get }
    /// What deleting the holder does to its targets.
    static var deleteRule: Relationship.DeleteRule { get }
    /// The declaring property on `Target` this property answers, such as `"notes"`, `"self"` for its own other side, or
    /// `nil` on a declaring side.
    static var source: String? { get }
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

/// The holder's schema records the relationship as `x-relationship`, or a pointer as `x-reference`, with the property
/// as Swift declares it, such as `"Note.tags: [Reference<Tag>]"` or `"Note.folder: Reference<Folder>?"`, then
/// `x-source` on an answering side and `x-delete-rule` when it is not `nullify`.
extension _RelationshipStorage: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        let reference: String = "Reference<\(String(describing: Description.Target.self))>"
        let property: String = "\(String(describing: Description.Holder.self)).\(Description.name)"
        var annotations: Set<JSONAnnotation> = [
            .keyword(Description.isReference ? "reference" : "relationship", values: ["\(property): \(Description.isMany ? "[\(reference)]" : reference + "?")"]),
        ]
        if let source = Description.source {
            annotations.insert(.keyword("source", values: [source]))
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

extension [String: JSONSchema] {
    /// Each type's `@Relationship`, `@Reference` and `@References` properties paired from the schemas, keyed by path,
    /// such as `"Note.tags"`: the type it points at, the property there that is its other side, such as `"notes"`, the
    /// kind of relationship its links belong to, and what deleting the holder does.
    ///
    /// An answering side pairs with the declaring side it names, which must target its type and be answered only once.
    /// The two shapes decide the kind: many and one is `oneToMany` (whichever side declares it), one and one is
    /// `oneToOne`, and many and many is `manyToMany`. A side answering itself is its own other side. A reference is a
    /// pointer, `toOne` or `toMany`, with no inverse.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` for a relationship below a type's top level, which no link can
    ///   name; for a source that is missing, is not a declaring side, targets another type or is answered twice; for a
    ///   declaring side nothing answers; for `cascade` unless the source holds one; and for `deny` on a holder of one,
    ///   unless it is a one-to-one.
    func relationships() throws(DatabaseError) -> [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule)] {
        // Every top-level relationship, read from its `x-relationship` or `x-reference`, such as
        // "Note.tags: [Reference<Tag>]", its `x-source` on an answering side, and its `x-delete-rule`.
        var properties: [(holder: String, name: String, target: String, isMany: Bool, isReference: Bool, source: String?, deleteRule: Relationship.DeleteRule)] = []
        for (type, schema) in self {
            var count: Int = 0
            if case .object(let object, _) = schema {
                for (_, property) in object {
                    for case .keyword(let keyword, let values) in property.annotations where keyword == "relationship" || keyword == "reference" {
                        let isReference: Bool = keyword == "reference"
                        let parts: [Substring] = values.first?.split(separator: ": ", maxSplits: 1) ?? []
                        guard parts.count == 2, parts[0].hasPrefix(type + ".") else {
                            throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) has a relationship it cannot describe: \(values).")
                        }
                        let name: String = String(parts[0].dropFirst(type.count + 1))
                        let declared: Substring = parts[1]
                        var source: String?
                        var deleteRule: Relationship.DeleteRule = .nullify
                        for annotation in property.annotations {
                            if case .keyword("source", let sources) = annotation { source = sources.first }
                            if case .keyword("delete-rule", let rules) = annotation, let rule = rules.first.flatMap(Relationship.DeleteRule.init) {
                                deleteRule = rule
                            }
                        }
                        if declared.hasPrefix("[Reference<") && declared.hasSuffix(">]") {
                            properties.append((type, name, String(declared.dropFirst(11).dropLast(2)), true, isReference, source, deleteRule))
                        } else if declared.hasPrefix("Reference<") && declared.hasSuffix(">?") {
                            properties.append((type, name, String(declared.dropFirst(10).dropLast(2)), false, isReference, source, deleteRule))
                        } else {
                            throw DatabaseError(code: SQLITE_MISUSE, message: "\(type).\(name) is a relationship of an unknown shape: \(declared).")
                        }
                        count += 1
                    }
                }
            }
            guard schema.json.count(of: "x-relationship") + schema.json.count(of: "x-reference") == count else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) has a @Relationship or @Reference below its top level. Only a top-level property can hold one.")
            }
        }

        // In path order, so that of two sides refused for the same mistake, the first is always the one named.
        properties.sort { ($0.holder, $0.name) < ($1.holder, $1.name) }

        // Each declaring side's answer, keyed by the declaring path, found from the answering sides.
        var answers: [String: (holder: String, name: String, isMany: Bool)] = [:]
        for property in properties {
            guard let source = property.source else { continue }
            let path: String = "\(property.holder).\(property.name)"
            if source == "self" {
                guard property.target == property.holder else {
                    throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers itself, but it points at \(property.target), not \(property.holder).")
                }
                continue
            }
            let named: String = "\(property.target).\(source)"
            guard let declaring = properties.first(where: { $0.holder == property.target && $0.name == source }) else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers \(named), but \(property.target) has no such relationship.")
            }
            guard !declaring.isReference else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers \(named), but \(named) is a reference, which nothing answers. Declare it with @Relationship instead.")
            }
            guard declaring.source == nil else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers \(named), but \(named) answers another relationship itself. Only a declaring side can be answered.")
            }
            guard declaring.target == property.holder else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers \(named), but \(named) targets \(declaring.target), not \(property.holder).")
            }
            if let other = answers[named] {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(named) is answered by both \(other.holder).\(other.name) and \(path). Only one property can answer it.")
            }
            answers[named] = (property.holder, property.name, property.isMany)
        }

        var relationships: [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule)] = [:]
        for property in properties {
            let path: String = "\(property.holder).\(property.name)"
            // The other side, if any, and whether it holds many.
            let other: (name: String, isMany: Bool)?
            if property.source == "self" {
                other = (property.name, property.isMany)
            } else if let source = property.source {
                let declaring = properties.first { $0.holder == property.target && $0.name == source }!
                other = (source, declaring.isMany)
            } else if let answer = answers[path] {
                other = (answer.name, answer.isMany)
            } else if property.isReference {
                other = nil
            } else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) is a relationship, but nothing answers it. Answer it on \(property.target) with @Relationship(source: \\\(property.holder).\(property.name)), or make it \(property.isMany ? "@References" : "@Reference").")
            }
            let kind: Relationship.Kind = switch (property.isMany, other?.isMany) {
            case (_, nil): property.isMany ? .toMany : .toOne
            case (true, true): .manyToMany
            case (false, false): .oneToOne
            default: .oneToMany
            }

            // Cascade only where each target belongs to this holder alone, deny only where the holder holds many or
            // its one target holds it alone.
            switch property.deleteRule {
            case .cascade where other == nil:
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) cascades, but it is a reference, so each \(property.target) may belong to others. Only a relationship whose source holds one can cascade.")
            case .cascade where other?.isMany == true:
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) cascades, but \(property.target).\(other!.name) holds many, so each \(property.target) may belong to others. Only a relationship whose source holds one can cascade.")
            case .deny where !property.isMany && kind != .oneToOne:
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) denies, but it holds one \(property.target) that others may hold too. Only a relationship holding many, or a one-to-one, can deny.")
            default:
                break
            }
            relationships[path] = (property.target, other?.name, kind, property.deleteRule)
        }
        return relationships
    }
}
