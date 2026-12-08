import Versioning

/// The read-only references of a `@References` property, in the order they were added, with what it takes to read and
/// change the same list again on its own: the value they belong to, its zone, and the value itself.
///
/// ```swift
/// note.tags.map(\.id)               // [Tag.ID], in the order they were added
/// note.tags.isEmpty                 // whether the note has any tags
/// try context.fetch(note.tags)      // [Tag], as the context has them now
/// NoteTags(tags: note.tags)         // a view with `@Referenced` needs nothing else
/// ```
///
/// Only the database and the property make one. Its list is every reference whose source or target path is `source`,
/// in `zone`, ordered as ``Reference`` sorts, by when each reference was made and then by the target's id. A reference
/// may hold `source` at either end: a property that is its own other side, such as `Contact.friends`, puts the lesser
/// id first.
///
/// Equality and hashing compare the references, the value they belong to and its zone, so two lists read from
/// different values are never equal, even when both are empty. They ignore the copy of the value carried with them.
public struct References<Target: Identifiable>: RandomAccessCollection, Hashable, Sendable where Target.ID: Decodable {
    /// The references, in the order they were added.
    let elements: [Reference<Target>]
    /// The type, property and id of the value these references belong to, such as a note's `tags`, or `nil` for
    /// references read from no property, as a key path's placeholder decodes them.
    private(set) var source: Relationship.Reference.Path?
    /// The zone of the value these references belong to, as the database stores it, or `nil` for a value made in code,
    /// which is in a context's own `zone`.
    let zone: JSONRepresentation?
    /// The value these references belong to, as it was when its property was read, so that a context that has none of
    /// it, being new or deleted here or elsewhere, inserts it again with the first reference added to it.
    private(set) var holder: (any Encodable & Sendable)?

    /// `elements` from `source` in `zone`, sorted in the order they were added.
    init(_ elements: [Reference<Target>] = [], source: Relationship.Reference.Path? = nil, zone: JSONRepresentation? = nil) {
        self.elements = elements.sorted()
        self.source = source
        self.zone = zone
    }

    /// The references the `@Reference` or `@References` property at `keyPath` of `holder` keeps, held by `holder`, or
    /// none when it has no such property pointing at `Target`, which a context then refuses.
    init<Holder: Codable & Identifiable & Sendable>(_ holder: Holder, at keyPath: PartialKeyPath<Holder>) where Holder.ID: Codable & Sendable {
        let name: String? = keyPath.referenceName
        // Kept in the property's storage, `_tags`, which even a `@Reference` holding nothing has.
        let stored: Self? = name.flatMap { Mirror(reflecting: holder).descendant("_" + $0, "references") as? Self }
        self = (stored ?? Self()).held(by: holder, at: name)
    }

    /// These references, knowing `holder` as their source, even when it was made in code rather than fetched, and
    /// carrying it.
    func held<Holder: Encodable & Identifiable & Sendable>(by holder: Holder, at name: String?) -> Self where Holder.ID: Encodable {
        var held: Self = self
        held.source = source ?? Relationship.Reference.Path(type: String(describing: Holder.self), path: name, id: JSONRepresentation(identifier: holder.id))
        held.holder = holder
        return held
    }

    public var startIndex: Int { elements.startIndex }

    public var endIndex: Int { elements.endIndex }

    public subscript(position: Int) -> Reference<Target> { elements[position] }
}

extension References {
    /// Compares the references, the value they belong to and its zone.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.elements == rhs.elements && lhs.source == rhs.source && lhs.zone == rhs.zone
    }

    /// Hashes the references, the value they belong to and its zone.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(elements)
        hasher.combine(source)
        hasher.combine(zone)
    }
}

extension References: Encodable where Target.ID: Encodable {
    /// Writes the targets' ids, in order, as `Reference` writes one, so a key path to a `@References` property finds
    /// the ids its placeholder holds, and a predicate on `note.tags` reads as a filter on `$._tags`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(elements)
    }
}
