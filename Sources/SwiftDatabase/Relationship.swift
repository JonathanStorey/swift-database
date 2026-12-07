import CSQLite
public import Versioning

/// Makes a property a read-only reference to one value, each link held by a ``Relationship/Reference`` row rather than
/// inside the holder's JSON, such as `@Reference var cover: Reference<Photo>?`.
///
/// ```swift
/// struct Folder: Codable, Identifiable {
///     var id: String
///     @References(deleteRule: .cascade) var notes: References<Note>
/// }
///
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Reference(from: \Folder.notes) var folder: Reference<Folder>?
///     @References var tags: References<Tag>
///     @References var related: References<Note>
/// }
///
/// struct Tag: Codable, Identifiable {
///     var id: Int
///     @References(from: \Note.tags) var notes: References<Note>
/// }
///
/// note.tags.map(\.id)  // [Tag.ID], in the order they were linked
/// note.folder?.id      // Folder.ID
/// ```
///
/// The property is `Reference<Target>?` for `@Reference` or `References<Target>` for `@References`, and has no
/// initial value: it is empty until it is filled from its links.
///
/// A reference that another property answers with `from:`, as `Note.folder` answers `Folder.notes`, is a relationship
/// between the two, and their two shapes decide its kind: many answered by one is one-to-many, one by one is
/// one-to-one, and many by many is many-to-many. A reference nothing answers, such as `Note.related`, is a pointer its
/// target knows nothing of.
///
/// `deleteRule` says what deleting the holder does, and only a side without `from:` has one. The pairing checks it:
/// `.cascade` needs an answer that holds one, so that each target belongs to this holder alone, and `.deny` needs a
/// holder that holds many, or a one-to-one.
///
/// The macro stores the property privately as `_cover`, whose type carries the reference, so it survives decoding and
/// the holder's schema records it under `_cover`, such as `{"x-reference": "Album.cover: Reference<Photo>?"}`, with
/// `x-delete-rule` when it is not `nullify`. It is never encoded, so the holder's JSON and a server never see it.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// A ``Reference(deleteRule:)`` naming the type it points at, which must be the type in the property's `Reference`,
/// such as `@Reference(to: Photo.self) var cover: Reference<Photo>?`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference<Target: Identifiable & Codable>(to: Target.Type, deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// Makes a property the other side of a reference on its target, such as
/// `@Reference(from: \Folder.notes) var folder: Reference<Folder>?`.
///
/// `inverse` is a property on the type this property points at, which must point back at this property's type and
/// have no `from:` of its own. On a type pointing at itself, `\Contact.self` makes the property its own other side, so
/// that its links read the same from either end.
///
/// The schema records it as `x-source`, the other property's name, such as `{"x-reference": "Note.folder:
/// Reference<Folder>?", "x-source": "notes"}`, or `"self"`.
@attached(accessor)
@attached(peer, names: prefixed(_), prefixed(_Relationship_))
public macro Reference<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// Makes a property a read-only list of references, in the order they were linked, as ``Reference(deleteRule:)`` does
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
/// were linked.
public struct _RelationshipStorage<Description: _RelationshipDescription>: Hashable, Sendable {
    /// The references, in the order they were linked.
    public let references: References<Description.Target>

    /// No references.
    public init() {
        references = References()
    }

    /// `references` of `source` in `zone`, in the order they were linked.
    init(_ references: [Reference<Description.Target>], source: Relationship.Reference.Path? = nil, zone: JSONRepresentation? = nil) {
        self.references = References(references, source: source, zone: zone)
    }
}

extension _RelationshipStorage: Codable {
    /// The references the decoder's `userInfo` holds for this property, from the holder's links.
    ///
    /// Without links in `userInfo`, as when a schema or a key path's placeholder is decoded, the JSON may hold the
    /// targets' ids instead: a list for `@References`, one id for `@Reference`. That lets
    /// `JSONRepresentation.Path(keyPath: \Note.tags)` find the property at `$._tags`, since a reference encodes as its
    /// id. Saved JSON never holds them, since the property is never encoded, so a value decoded without links has none.
    public init(from decoder: any Decoder) throws {
        let holderType: String = String(describing: Description.Holder.self)
        guard let links = decoder.userInfo[.links] as? [Relationship.Reference], let id = decoder.userInfo[.holder] as? JSONRepresentation else {
            let container = try? decoder.singleValueContainer()
            let ids: [Description.Target.ID] = Description.isMany
                ? (try? container?.decode([Description.Target.ID].self)) ?? []
                : (try? container?.decode(Description.Target.ID.self)).map { [$0] } ?? []
            let holder = Relationship.Reference.Path(type: holderType, path: Description.name, id: .null)
            self.init(ids.compactMap { (id: Description.Target.ID) -> Reference<Description.Target>? in
                guard let encodable = id as? any Encodable, let json = try? JSONRepresentation(encodable) else { return nil }
                let target = Relationship.Reference.Path(type: String(describing: Description.Target.self), path: nil, id: json)
                return try? Reference<Description.Target>(Relationship.Reference(source: holder, target: target), holder: holder)
            })
            return
        }
        let holder = Relationship.Reference.Path(type: holderType, path: Description.name, id: id)
        let zone: JSONRepresentation? = decoder.userInfo[.zone] as? JSONRepresentation
        // A link of this property names the holder at one end. One whose other id is not a `Target.ID` is left out.
        self.init(links.compactMap { (link: Relationship.Reference) -> Reference<Description.Target>? in
            guard link.source == holder || link.target == holder else { return nil }
            return try? Reference<Description.Target>(link, holder: holder, zone: zone)
        }, source: holder, zone: zone)
    }

    /// Writes `null`. A keyed container leaves the property out instead.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

/// The holder's schema records the property as `x-reference`, as Swift declares it, such as
/// `"Note.tags: References<Tag>"` or `"Note.folder: Reference<Folder>?"`, then `x-source` on an answering side and
/// `x-delete-rule` when it is not `nullify`.
extension _RelationshipStorage: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        let target: String = String(describing: Description.Target.self)
        let property: String = "\(String(describing: Description.Holder.self)).\(Description.name)"
        var annotations: Set<JSONAnnotation> = [
            .keyword("reference", values: ["\(property): \(Description.isMany ? "References<\(target)>" : "Reference<\(target)>?")"]),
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

// Synthesized `Codable` calls these instead of the generic methods, so a relationship is never read from JSON or written.
extension KeyedDecodingContainer {
    /// The references the decoder's `userInfo` holds for this property.
    ///
    /// The key is read as optional first so that recording a schema, which reports every key as present, sees the
    /// property and its annotations. Saved JSON never holds the key, so a fetch reads the property through
    /// `superDecoder(forKey:)`, whose `userInfo` carries the holder's links.
    public func decode<Description>(_ type: _RelationshipStorage<Description>.Type, forKey key: Key) throws -> _RelationshipStorage<Description> {
        if let storage = try decodeIfPresent(type, forKey: key) { return storage }
        return try _RelationshipStorage(from: superDecoder(forKey: key))
    }
}

extension CodingUserInfoKey {
    /// Every saved link touching the value being decoded, as `[Relationship.Reference]`, which fill its `@Reference`
    /// and `@References` properties.
    static let links = CodingUserInfoKey(rawValue: "SwiftDatabase.links")!
    /// The id of the value being decoded, as `JSONRepresentation`, which names it in its links.
    static let holder = CodingUserInfoKey(rawValue: "SwiftDatabase.holder")!
    /// The zone of the value being decoded, as `JSONRepresentation`, which its references keep so their targets are
    /// read from the same zone.
    static let zone = CodingUserInfoKey(rawValue: "SwiftDatabase.zone")!
}

extension KeyedEncodingContainer {
    public mutating func encode<Description>(_ value: _RelationshipStorage<Description>, forKey key: Key) throws {}
}

extension [String: JSONSchema] {
    /// Each type's `@Reference` and `@References` properties paired from the schemas, keyed by path, such as
    /// `"Note.tags"`: the type it points at, the property there that is its other side, such as `"notes"`, the kind of
    /// relationship its links belong to, and what deleting the holder does.
    ///
    /// An answering side, one with `from:`, pairs with the property it names, which must point back at its type, answer
    /// nothing itself and be answered only once. The two shapes decide the kind: many and one is `oneToMany` (whichever
    /// side answers), one and one is `oneToOne`, and many and many is `manyToMany`. A side answering itself is its own
    /// other side. A reference nothing answers is a pointer, `toOne` or `toMany`, with no inverse.
    ///
    /// `isSource` says whether a link starts from this side: true unless it answers another property with `from:`.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` for a reference below a type's top level, which no link can name;
    ///   for a `from:` that is missing, answers another itself, targets another type or is answered twice; for
    ///   `cascade` unless the answer holds one; and for `deny` on a holder of one, unless it is a one-to-one.
    func relationships() throws(DatabaseError) -> [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule, isSource: Bool)] {
        // Every top-level reference, read from its `x-reference`, such as "Note.tags: References<Tag>", its `x-source`
        // on an answering side, and its `x-delete-rule`.
        var properties: [(holder: String, name: String, target: String, isMany: Bool, source: String?, deleteRule: Relationship.DeleteRule)] = []
        for (type, schema) in self {
            var count: Int = 0
            if case .object(let object, _) = schema {
                for (_, property) in object {
                    for case .keyword("reference", let values) in property.annotations {
                        let parts: [Substring] = values.first?.split(separator: ": ", maxSplits: 1) ?? []
                        guard parts.count == 2, parts[0].hasPrefix(type + ".") else {
                            throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) has a reference it cannot describe: \(values).")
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
                        } else if declared.hasPrefix("Reference<") && declared.hasSuffix(">?") {
                            properties.append((type, name, String(declared.dropFirst(10).dropLast(2)), false, source, deleteRule))
                        } else {
                            throw DatabaseError(code: SQLITE_MISUSE, message: "\(type).\(name) is a reference of an unknown shape: \(declared).")
                        }
                        count += 1
                    }
                }
            }
            guard schema.json.count(of: "x-reference") == count else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) has a @Reference or @References below its top level. Only a top-level property can hold one.")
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
                    throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers itself, but it points at \(property.target), not \(property.holder).")
                }
                continue
            }
            let named: String = "\(property.target).\(source)"
            guard let declaring = properties.first(where: { $0.holder == property.target && $0.name == source }) else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers \(named), but \(property.target) has no such reference.")
            }
            guard declaring.source == nil else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers \(named), but \(named) answers another reference itself. Only a reference without from: can be answered.")
            }
            guard declaring.target == property.holder else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) answers \(named), but \(named) targets \(declaring.target), not \(property.holder).")
            }
            if let other = answers[named] {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(named) is answered by both \(other.holder).\(other.name) and \(path). Only one property can answer it.")
            }
            answers[named] = (property.holder, property.name, property.isMany)
        }

        var relationships: [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule, isSource: Bool)] = [:]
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

            // Cascade only where each target belongs to this holder alone, deny only where the holder holds many or
            // its one target holds it alone.
            switch property.deleteRule {
            case .cascade where other == nil:
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) cascades, but nothing answers it, so each \(property.target) may belong to others. Only a reference whose answer holds one can cascade: answer it on \(property.target) with @Reference(from: \\\(property.holder).\(property.name)).")
            case .cascade where other?.isMany == true:
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) cascades, but \(property.target).\(other!.name) holds many, so each \(property.target) may belong to others. Only a reference whose answer holds one can cascade.")
            case .deny where !property.isMany && kind != .oneToOne:
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(path) denies, but it holds one \(property.target) that others may hold too. Only a reference holding many, or a one-to-one, can deny.")
            default:
                break
            }
            relationships[path] = (property.target, other?.name, kind, property.deleteRule, property.source == nil || property.source == "self")
        }
        return relationships
    }
}
