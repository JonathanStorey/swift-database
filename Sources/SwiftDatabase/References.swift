import Versioning

/// The read-only references of a `@References` property, in the order they were added, with what it takes to read the
/// same list again: the value they belong to and its zone.
///
/// ```swift
/// note.tags.map(\.id)  // [Tag.ID], in the order they were added
/// note.tags.isEmpty    // whether the note has any tags
/// ```
///
/// Only the database makes one. Its list is every reference whose source or target path is `source`, in `zone`, ordered
/// as ``Reference`` sorts, by when each reference was made and then by the target's id. A reference may hold `source`
/// at either end: a property that is its own other side, such as `Contact.friends`, puts the lesser id first.
///
/// Equality and hashing compare the references, the value they belong to and its zone, so two lists read from
/// different values are never equal, even when both are empty.
public struct References<Target: Identifiable>: RandomAccessCollection, Hashable, Sendable where Target.ID: Decodable {
    /// The references, in the order they were added.
    let elements: [Reference<Target>]
    /// The type, property and id of the value these references belong to, such as a note's `tags`, or `nil` for a
    /// value made in code rather than fetched, whose references are always empty.
    let source: Relationship.Reference.Path?
    /// The zone of the value these references belong to, as the database stores it, or `nil` until it is fetched.
    let zone: JSONRepresentation?

    /// `elements` from `source` in `zone`, sorted in the order they were added.
    init(_ elements: [Reference<Target>] = [], source: Relationship.Reference.Path? = nil, zone: JSONRepresentation? = nil) {
        self.elements = elements.sorted()
        self.source = source
        self.zone = zone
    }

    /// The references the `@References` or `@Reference` property `name` of `root` keeps in its storage, which the macro
    /// names `_tags`, so that a `@Reference` holding nothing still knows its source and zone, or `nil` when `root` has
    /// no such property pointing at `Target`.
    init?(of root: Any, at name: String) {
        guard let references = Mirror(reflecting: root).descendant("_" + name, "references") as? Self else { return nil }
        self = references
    }

    public var startIndex: Int { elements.startIndex }

    public var endIndex: Int { elements.endIndex }

    public subscript(position: Int) -> Reference<Target> { elements[position] }
}

extension References: Encodable where Target.ID: Encodable {
    /// Writes the targets' ids, in order, as `Reference` writes one, so a key path to a `@References` property finds
    /// the ids its placeholder holds, and a predicate on `note.tags` reads as a filter on `$._tags`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(elements)
    }
}
