import CSQLite
import Foundation
public import Versioning

/// The types `@Reference` and `@References` use.
///
/// A property that another property answers with `from:`, as `Note.folder` answers `Folder.notes`, is a relationship
/// between the two, and their two shapes decide its kind: many answered by one is one-to-many, one by one is
/// one-to-one, and many by many is many-to-many. A property nothing answers is one-sided: its target knows nothing of
/// it.
///
/// `deleteRule` says what deleting the holder does, and only a side without `from:` has one. The pairing checks it:
/// `.cascade` needs an answer that holds one, so that each target belongs to this holder alone. A target others may
/// hold too, such as a tag, takes `.deleteOrphans`, which any reference can have.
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
        /// Removing a reference from a `@Reference` or `@References` property under this rule lets go of its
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

extension Relationship {
    /// Where a `@Reference` or `@References` property is: which property of which value, in which zone. It is all a
    /// model's `$tags` holds, never the targets or their ids, which a context or a view reads afresh from it.
    ///
    /// Equality and hashing compare the property, the value and the zone, never the copy of the value carried along.
    struct Address: Hashable, Sendable {
        /// The holder's type, the property and the holder's id, or `nil` for one belonging to no value, as a view's
        /// storage starts.
        private(set) var source: Reference.Path?
        /// The holder's zone, or `nil` for a value made in code, which a context finds where it inserted the value, else
        /// in `Zone.default`.
        let zone: Zone?
        /// The holder as it was when its property was read, so that a context that has none of it, being new or deleted
        /// here or elsewhere, inserts it again with the first reference added to it.
        private(set) var holder: (any Encodable & Sendable)?

        /// The property `source`, in `zone`.
        init(source: Reference.Path? = nil, zone: Zone? = nil) {
            self.source = source
            self.zone = zone
        }

        /// This address, naming `holder`'s property `name` when decoding named none, as for a value made in code, and
        /// carrying `holder`.
        func held<Holder: Encodable & Identifiable & Sendable>(by holder: Holder, at name: String) -> Self where Holder.ID: Encodable {
            var held: Self = self
            held.source = source ?? Reference.Path(type: String(describing: Holder.self), path: name, id: JSONRepresentation(identifier: holder.id))
            held.holder = holder
            return held
        }

        /// The ids of `type` that `references` hold for this property, from either end, in the order they were added
        /// and then by id. One that is not a `T.ID` is left out.
        func ids<T: Identifiable>(of type: T.Type, in references: [Reference]) -> [T.ID] where T.ID: Decodable {
            // Each reference's other end, the target's id as JSON text, with when the reference was made.
            var found: [(timestamp: Timestamp, id: String)] = []
            for reference in references {
                if reference.source == source {
                    found.append((reference.timestamp, reference.target.id))
                } else if reference.target == source {
                    found.append((reference.timestamp, reference.source.id))
                }
            }
            found.sort { $0.timestamp != $1.timestamp ? $0.timestamp < $1.timestamp : $0.id < $1.id }
            let decoder = JSONDecoder()
            return found.compactMap { try? decoder.decode(T.ID.self, from: Data($0.id.utf8)) }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source == rhs.source && lhs.zone == rhs.zone
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(source)
            hasher.combine(zone)
        }
    }
}

/// The stored side of a `@Reference` or `@References` property: its address, which decoding gives the holder's id and
/// zone. Its type carries the property's description into the holder's schema.
public struct _RelationshipStorage<Description: _RelationshipDescription>: Hashable, Sendable {
    /// Where the property is, as decoding found it.
    let address: Relationship.Address

    /// Belonging to no value yet, as a property's storage starts.
    public init() {
        address = Relationship.Address()
    }

    /// At `address`, as decoding finds it.
    init(_ address: Relationship.Address) {
        self.address = address
    }
}

extension _RelationshipStorage where Description.Holder: Encodable & Identifiable & Sendable, Description.Holder.ID: Encodable {
    /// The address of the property in `holder`, carrying `holder`.
    func address(of holder: Description.Holder) -> Relationship.Address {
        address.held(by: holder, at: Description.name)
    }
}

extension Relationship.Address {
    /// Where reading a `@References` or `@Reference` property reports its address while `reported(by:)` runs a read,
    /// as Observation learns which properties a view reads by reading them.
    @TaskLocal static var reading: Reading?

    /// The address a read reported.
    final class Reading: @unchecked Sendable {
        /// The property's address, with the type its getter returns, `[Target]` or `Target?`, so a read that goes on
        /// past the property, such as `note.tags.first`, names none.
        private(set) var found: (address: Relationship.Address, type: Any.Type)?
        /// Whether the read reported two properties, as `a.tags.isEmpty ? a.tags : b.tags` does, so names neither.
        private(set) var isAmbiguous: Bool = false

        /// Reports the property at `address`, whose getter returns `type`, on the thread `reported(by:)` reads on.
        func report(_ address: Relationship.Address, as type: Any.Type) {
            if let found, found.address != address { isAmbiguous = true }
            found = (address, type)
        }
    }

    /// The address of the `@References` or `@Reference` property `read` reads, such as `note.tags`, which a call takes
    /// as an `@autoclosure` and runs here, or `\Note.tags` read on a placeholder. A model holds no references, so the
    /// property is read for which one it is, not for its values: the getter the macro writes reads the property's `$`
    /// handle, which knows its address, and reports it while `read` runs, as `withObservationTracking` learns what a
    /// closure reads. So a property is named as it reads, and still finds its references.
    ///
    /// - Throws: `DatabaseError.schema` naming `Value` when `read` reads no such property, as a plain array or a copy of
    ///   one does, or reads past one, as `note.tags.first` does, or reads two, or reads one that belongs to no value yet, as a view's storage before it is handed one.
    static func reported<Value>(by read: () throws(DatabaseError) -> Value) throws(DatabaseError) -> Relationship.Address {
        let reading = Reading()
        // What `read` throws, such as a fetch of the holder written in it, passed on.
        var failure: DatabaseError?
        $reading.withValue(reading) {
            do throws(DatabaseError) { _ = try read() } catch { failure = error }
        }
        if let failure { throw failure }
        guard let found: Relationship.Address = reading.found?.address, reading.found?.type == Value.self, !reading.isAmbiguous else {
            throw .schema("The \(Value.self) given is not a @References or @Reference property, such as note.tags, so it holds no references.")
        }
        guard found.source != nil else { throw .schema("The \(Value.self) given is a property of no value yet, as a view's storage before it is handed one.") }
        return found
    }
}

extension _RelationshipStorage: Codable {
    /// The address the decoder's `userInfo` names: the holder and its zone. Without them, as when a schema is
    /// recorded, it belongs to no value. It reads nothing from the JSON, which never holds it.
    public init(from decoder: any Decoder) throws {
        guard let holder = decoder.userInfo[.holder] as? Relationship.Reference.Path else {
            self.init()
            return
        }
        self.init(Relationship.Address(source: Relationship.Reference.Path(type: holder.type, path: Description.name, stored: holder.id),
                                       zone: decoder.userInfo[.zone] as? Zone))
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
    /// The address the decoder's `userInfo` names for this property.
    ///
    /// The key is read as optional first so that recording a schema, which reports every key as present, sees the
    /// property and its annotations. Saved JSON never holds the key, so a fetch reads the property through
    /// `superDecoder(forKey:)`, whose `userInfo` names the holder.
    @_documentation(visibility: internal)
    public func decode<Description>(_ type: _RelationshipStorage<Description>.Type, forKey key: Key) throws -> _RelationshipStorage<Description> {
        if let storage = try decodeIfPresent(type, forKey: key) { return storage }
        return try _RelationshipStorage(from: superDecoder(forKey: key))
    }
}

extension CodingUserInfoKey {
    /// The value being decoded, as `Relationship.Reference.Path` without a property: its type's name, which a value
    /// stored under a key names its own, and its id's JSON text, which name it in its references.
    static let holder = CodingUserInfoKey(rawValue: "SwiftDatabase.holder")!
    /// The zone of the value being decoded, as `Zone`, which its properties keep so their targets are read from the
    /// same zone.
    static let zone = CodingUserInfoKey(rawValue: "SwiftDatabase.zone")!
}

extension KeyedEncodingContainer {
    @_documentation(visibility: internal)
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
