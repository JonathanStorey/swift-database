import CSQLite
public import Versioning

/// Makes a property a read-only reference to one value, each reference held by a reference row of its own rather than
/// inside the holder's JSON, such as `@Reference var cover: Reference<Photo>`.
///
/// ```swift
/// struct Folder: Codable, Identifiable {
///     var id: String
///     @References(deleteRule: .cascade) var notes: References<Note>
/// }
///
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Reference(from: \Folder.notes) var folder: Reference<Folder>
///     @References var tags: References<Tag>
///     @References var related: References<Note>
/// }
///
/// struct Tag: Codable, Identifiable {
///     var id: Int
///     @References(from: \Note.tags) var notes: References<Note>
/// }
///
/// note.tags.map(\.id)   // [Tag.ID?], in the order they were added
/// note.tags[0]          // Reference<Tag> to the first tag added
/// note.folder.id        // Folder.ID?
/// note.folder == nil    // whether the note is in no folder
/// ```
///
/// The property is `Reference<Target>` for `@Reference` or `References<Target>` for `@References`, and has no initial
/// value: it is empty until it is filled from its references.
///
/// A reference that another property answers with `from:`, as `Note.folder` answers `Folder.notes`, is a relationship
/// between the two, and their two shapes decide its kind: many answered by one is one-to-many, one by one is
/// one-to-one, and many by many is many-to-many. A reference nothing answers, such as `Note.related`, is one-sided: its
/// target knows nothing of it.
///
/// `deleteRule` says what deleting the holder does, and only a side without `from:` has one. The pairing checks it:
/// `.cascade` needs an answer that holds one, so that each target belongs to this holder alone. A target others may
/// hold too, such as a tag, takes `.deleteOrphans`, which any reference can have.
///
/// The macro stores the property privately as `_cover`, whose type carries the reference, so it survives decoding and
/// the holder's schema records it under `_cover`, such as `{"x-reference": "Album.cover: Reference<Photo>"}`, with
/// `x-delete-rule` when it is not `nullify`. It is never encoded, so the holder's JSON and a server never see it.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// A ``Reference(deleteRule:)`` naming the type it points at, which must be the type in the property's `Reference`,
/// such as `@Reference(to: Photo.self) var cover: Reference<Photo>`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference<Target: Identifiable & Codable>(to: Target.Type, deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// Makes a property the other side of a reference on its target, such as
/// `@Reference(from: \Folder.notes) var folder: Reference<Folder>`.
///
/// `inverse` is a property on the type this property points at, which must point back at this property's type and
/// have no `from:` of its own. On a type pointing at itself, `\Contact.self` makes the property its own other side, so
/// that its references read the same from either end.
///
/// The schema records it as `x-source`, the other property's name, such as `{"x-reference": "Note.folder:
/// Reference<Folder>", "x-source": "notes"}`, or `"self"`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// Makes a property a read-only list of references, in the order they were added, as ``Reference(deleteRule:)`` does
/// for one, such as `@References(deleteRule: .cascade) var notes: References<Note>`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro References(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// A ``References(deleteRule:)`` naming the type it points at, which must be the type in the property's `Reference`,
/// such as `@References(to: Note.self) var notes: References<Note>`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro References<Target: Identifiable & Codable>(to: Target.Type, deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// Makes a list the other side of a reference on its target, as ``Reference(from:)`` does for one, such as
/// `@References(from: \Note.tags) var notes: References<Note>`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro References<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// The types `@Reference` and `@References` use.
public enum Relationship {

    /// What deleting a value does to the values its reference points at. `.nullify` and `.cascade` mean what they
    /// mean in SwiftData.
    public enum DeleteRule: String, Hashable, Sendable {
        /// The references are deleted, so the targets simply lose their reference back. The default, and what happens
        /// to every reference of a deleted value anyway.
        case nullify
        /// The references and the targets are deleted, and each target's own rules follow. Only a reference whose
        /// answer holds one can cascade, so that each target belongs to this holder alone.
        case cascade
        /// The references are deleted, then each target nothing else refers to is deleted too, by its own rules, as
        /// Hibernate's `orphanRemoval` does. A target another value still holds, through any property, stays.
        ///
        /// A relationship counts from either side, so a tag stays while any note holds it, and while a property of
        /// its own answers a value that stays. A one-sided reference counts only for its target: a value's own
        /// one-sided references never keep it.
        ///
        /// Removing a reference from a `@Relationship` or `@Relationships` property under this rule lets go of its
        /// target the same way: when the context saves, or the transaction ends, a target nothing holds is deleted.
        /// So a value moved from one holder to another within one save stays. `.cascade` and `.nullify` act only on
        /// deleting the holder.
        case deleteOrphans
    }
}

extension Relationship {
    /// The kind of relationship a property belongs to, from the shapes of its two sides.
    public enum Kind: String, Hashable, Sendable {
        /// A `@Reference` nothing answers: it points at one value, and the far side knows nothing of it.
        case toOne
        /// A `@References` nothing answers: it points at many values, and the far side knows nothing of them.
        case toMany
        /// Each side holds one value.
        case oneToOne
        /// One side holds many values, such as `Folder.notes`, and the other one, such as `Note.folder`.
        case oneToMany
        /// Each side holds many values.
        case manyToMany
    }

    /// One property paired with its other side, as `[String: JSONSchema].relationships()` pairs it: the type it points
    /// at, the property there that is its other side, if any, the kind of relationship, what deleting the holder does,
    /// whether its references start from this side, and whether it holds many values.
    typealias Pairing = (target: String, inverse: String?, kind: Kind, deleteRule: DeleteRule, isSource: Bool, isMany: Bool)
}

/// A property as `@Reference` or `@References` describes it, in a type the macro writes for each
/// property.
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
    /// The property on `Target` this property answers, its `from:`, such as `"notes"`, `"self"` for its own other side,
    /// or `nil` when it answers nothing.
    static var source: String? { get }
}

/// The stored side of a `@Reference` or `@References` property: its references, in the order they
/// were added.
public struct _RelationshipStorage<Description: _RelationshipDescription>: Hashable {
    /// The references, in the order they were added.
    public let references: References<Description.Target>

    /// No references.
    public init() {
        references = References()
    }

    /// `references`, as decoding fills them.
    init(_ references: References<Description.Target>) {
        self.references = references
    }
}

extension _RelationshipStorage: Sendable where Description.Target.ID: Sendable {}

extension _RelationshipStorage where Description.Holder: Encodable & Identifiable & Sendable, Description.Holder.ID: Encodable {
    /// The references, held by `holder`, so they read and change on their own, as a `@References` property gives them.
    public func references(of holder: Description.Holder) -> References<Description.Target> {
        references.held(by: holder, at: Description.name)
    }

    /// The newest reference, held by `holder`, so it reads and changes on its own, as a `@Reference` property gives it.
    public func reference(of holder: Description.Holder) -> Reference<Description.Target> {
        Reference(references(of: holder))
    }
}

extension _RelationshipStorage: Codable {
    /// The references the decoder's `userInfo` holds for this property, from the holder's references, or none, with
    /// the holder's address alone, when it holds the holder's id without references.
    ///
    /// Without references in `userInfo`, as when a schema or a key path's placeholder is decoded, the JSON may hold the
    /// targets' ids instead: a list for `@References`, one id for `@Reference`. That lets
    /// `JSONRepresentation.Path(keyPath: \Note.tags)` find the property at `$._tags`, since a reference encodes as its
    /// id. Saved JSON never holds them, since the property is never encoded, so a value decoded without references has
    /// none.
    public init(from decoder: any Decoder) throws {
        // A value stored under a key is held under its storage name, which the decoder names.
        let holderType: String = decoder.userInfo[.holderType] as? String ?? String(describing: Description.Holder.self)
        guard let id = decoder.userInfo[.holder] as? String else {
            let container = try? decoder.singleValueContainer()
            let ids: [Description.Target.ID] = Description.isMany
                ? (try? container?.decode([Description.Target.ID].self)) ?? []
                : (try? container?.decode(Description.Target.ID.self)).map { [$0] } ?? []
            self.init(References(ids))
            return
        }
        let holder = Relationship.Reference.Path(type: holderType, path: Description.name, stored: id)
        let zone: JSONRepresentation? = decoder.userInfo[.zone] as? JSONRepresentation
        // A type with only `@Relationships` and `@Relationship` properties is fetched without its references, which
        // those never hold: its properties get their address alone.
        guard let references = decoder.userInfo[.references] as? [Relationship.Reference] else {
            self.init(References(source: holder, zone: zone))
            return
        }
        self.init(References(references, from: holder, zone: zone, read: decoder.userInfo[.read] as? References<Description.Target>.Read))
    }

    /// Writes `null`. A keyed container leaves the property out instead.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

/// The holder's schema records the property as `x-reference`, as Swift declares it, such as
/// `"Note.tags: References<Tag>"` or `"Note.folder: Reference<Folder>"`, then `x-source` on an answering side and
/// `x-delete-rule` when it is not `nullify`.
extension _RelationshipStorage: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        let target: String = String(describing: Description.Target.self)
        let property: String = "\(String(describing: Description.Holder.self)).\(Description.name)"
        var annotations: Set<JSONAnnotation> = [
            .keyword("reference", values: ["\(property): \(Description.isMany ? "References<\(target)>" : "Reference<\(target)>")"]),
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

// Synthesized `Codable` calls these instead of the generic methods, so a relationship is never read from JSON or
// written.
extension KeyedDecodingContainer {
    /// The references the decoder's `userInfo` holds for this property.
    ///
    /// The key is read as optional first so that recording a schema, which reports every key as present, sees the
    /// property and its annotations. Saved JSON never holds the key, so a fetch reads the property through
    /// `superDecoder(forKey:)`, whose `userInfo` carries the holder's references.
    public func decode<Description>(_ type: _RelationshipStorage<Description>.Type, forKey key: Key) throws -> _RelationshipStorage<Description> {
        if let storage = try decodeIfPresent(type, forKey: key) { return storage }
        return try _RelationshipStorage(from: superDecoder(forKey: key))
    }
}

extension CodingUserInfoKey {
    /// Every saved reference touching the value being decoded, as `[Relationship.Reference]`, which fill its
    /// `@Reference` and `@References` properties.
    static let references = CodingUserInfoKey(rawValue: "SwiftDatabase.references")!
    /// The id of the value being decoded, as its stored JSON text, which names it in its references.
    static let holder = CodingUserInfoKey(rawValue: "SwiftDatabase.holder")!
    /// The zone of the value being decoded, as `JSONRepresentation`, which its references keep so their targets are
    /// read from the same zone.
    static let zone = CodingUserInfoKey(rawValue: "SwiftDatabase.zone")!
    /// The type name of the value being decoded, as `String`, when it is not its Swift type's, as for a value stored
    /// under a key, which its references name.
    static let holderType = CodingUserInfoKey(rawValue: "SwiftDatabase.holderType")!
    /// When a context read the references, as `References.Read`, so it can tell whether reading them again would give
    /// the same.
    static let read = CodingUserInfoKey(rawValue: "SwiftDatabase.read")!
}

extension KeyedEncodingContainer {
    public mutating func encode<Description>(_ value: _RelationshipStorage<Description>, forKey key: Key) throws {}
}

extension [String: JSONSchema] {
    /// Each type's `@Reference` and `@References` properties paired from the schemas, keyed by path, such as
    /// `"Note.tags"`: the type it points at, the property there that is its other side, such as `"notes"`, the kind of
    /// relationship its references belong to, and what deleting the holder does.
    ///
    /// An answering side, one with `from:`, pairs with the property it names, which must point back at its type, answer
    /// nothing itself and be answered only once. The two shapes decide the kind: many and one is `oneToMany` (whichever
    /// side answers), one and one is `oneToOne`, and many and many is `manyToMany`. A side answering itself is its own
    /// other side. A reference nothing answers is a one-sided reference, `toOne` or `toMany`, with no inverse.
    ///
    /// `isSource` says whether a reference starts from this side: true unless it answers another property with `from:`.
    /// `isMany` says whether it is a `@References`.
    ///
    /// - Throws: `DatabaseError.schema` for a reference below a type's top level, which no reference can name;
    ///   for a `from:` that is missing, answers another itself, targets another type or is answered twice; and for
    ///   `cascade` unless the answer holds one.
    func relationships() throws(DatabaseError) -> [String: Relationship.Pairing] {
        // Every top-level reference, read from its `x-reference`, such as "Note.tags: References<Tag>", its `x-source`
        // on an answering side, and its `x-delete-rule`.
        var properties: [(holder: String, name: String, target: String, isMany: Bool, source: String?, deleteRule: Relationship.DeleteRule)] = []
        // A stored value's schema is its type's, so its references are its type's, added below.
        for (type, schema) in self where !type.isStorageName {
            var count: Int = 0
            if case .object(let object, _) = schema {
                for (_, property) in object {
                    for case .keyword("reference", let values) in property.annotations {
                        let parts: [Substring] = values.first?.split(separator: ": ", maxSplits: 1) ?? []
                        guard parts.count == 2, parts[0].hasPrefix(type + ".") else {
                            throw .schema("\(type) has a reference it cannot describe: \(values).")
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
                        if declared.hasPrefix("References<") && declared.hasSuffix(">") {
                            properties.append((type, name, String(declared.dropFirst(11).dropLast(1)), true, source, deleteRule))
                        } else if declared.hasPrefix("Reference<") && declared.hasSuffix(">") {
                            properties.append((type, name, String(declared.dropFirst(10).dropLast(1)), false, source, deleteRule))
                        } else {
                            throw .schema("\(type).\(name) is a reference of an unknown shape: \(declared).")
                        }
                        count += 1
                    }
                }
            }
            guard schema.json.count(of: "x-reference") == count else {
                throw .schema("\(type) has a @Reference or @References below its top level. Only a top-level property can hold one.")
            }
        }

        // In path order, so that of two sides refused for the same mistake, the first is always the one named.
        properties.sort { ($0.holder, $0.name) < ($1.holder, $1.name) }

        // Each answered side's answer, keyed by the answered path, found from the answering sides.
        var answers: [String: (holder: String, name: String, isMany: Bool)] = [:]
        for property in properties {
            guard let source = property.source else { continue }
            let path: String = "\(property.holder).\(property.name)"
            if source == "self" {
                guard property.target == property.holder else {
                    throw .schema("\(path) answers itself, but it points at \(property.target), not \(property.holder).")
                }
                continue
            }
            let named: String = "\(property.target).\(source)"
            guard let declaring = properties.first(where: { $0.holder == property.target && $0.name == source }) else {
                throw .schema("\(path) answers \(named), but \(property.target) has no such reference.")
            }
            guard declaring.source == nil else {
                throw .schema("\(path) answers \(named), but \(named) answers another reference itself. Only a reference without from: can be answered.")
            }
            guard declaring.target == property.holder else {
                throw .schema("\(path) answers \(named), but \(named) targets \(declaring.target), not \(property.holder).")
            }
            if let other = answers[named] {
                throw .schema("\(named) is answered by both \(other.holder).\(other.name) and \(path). Only one property can answer it.")
            }
            answers[named] = (property.holder, property.name, property.isMany)
        }

        var relationships: [String: Relationship.Pairing] = [:]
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
            } else {
                other = nil
            }
            let kind: Relationship.Kind = switch (property.isMany, other?.isMany) {
            case (_, nil): property.isMany ? .toMany : .toOne
            case (true, true): .manyToMany
            case (false, false): .oneToOne
            default: .oneToMany
            }

            // Cascade only where each target belongs to this holder alone. A shared target takes `deleteOrphans`.
            if property.deleteRule == .cascade, other == nil {
                throw .schema("\(path) cascades, but nothing answers it, so each \(property.target) may belong to others. Use .deleteOrphans to delete each \(property.target) nothing else refers to, or answer it on \(property.target) with @Reference(from: \\\(property.holder).\(property.name)).")
            }
            if property.deleteRule == .cascade, let other, other.isMany {
                throw .schema("\(path) cascades, but \(property.target).\(other.name) holds many, so each \(property.target) may belong to others. Use .deleteOrphans to delete each \(property.target) nothing else refers to.")
            }
            relationships[path] = (property.target, other?.name, kind, property.deleteRule, property.source == nil || property.source == "self", property.isMany)
            // A value of the holder stored under a key holds the same one-sided references. A relationship's other side
            // names the holder's type, which a stored value is not, so it holds none of those.
            if other == nil, self[String(storageOf: property.holder)] != nil {
                relationships["\(String(storageOf: property.holder)).\(property.name)"] = relationships[path]
            }
        }
        return relationships
    }
}
