import Foundation
import Versioning

/// The read-only references of a `@References` property, each a ``Reference`` to one target in the order they were
/// added, with what it takes to read and change the same list again on its own: the value they belong to, its zone,
/// and the value itself.
///
/// ```swift
/// note.tags.map(\.id)                      // [Tag.ID?], in the order they were added
/// note.tags.contains { $0.id == tagID }    // whether the note has that tag
/// try context.fetch(note.tags)             // [Tag], as the context has them now
/// NoteTags(tags: note.tags)                // a view with `@Referenced` needs nothing else
/// ForEach(note.tags) { TagRow(tag: $0) }   // and one with `@Referenced` per tag
/// ```
///
/// Only the database and the property make one. Its list is every reference whose source or target path is `source`,
/// in `zone`, ordered by when each reference was made and then by the target's id. A reference may hold `source` at
/// either end: a property that is its own other side, such as `Contact.friends`, puts the lesser
/// id first.
///
/// Equality and hashing compare the ids, the value they belong to and its zone, so two lists read from
/// different values are never equal, even when both are empty. They ignore the copy of the value carried with them.
public struct References<Target: Identifiable>: RandomAccessCollection, Hashable where Target.ID: Decodable {
    /// The targets' ids, in the order they were added.
    let ids: [Target.ID]
    /// The type, property and id of the value these references belong to, such as a note's `tags`, or `nil` for
    /// references read from no property, as a key path's placeholder decodes them.
    private(set) var source: Relationship.Reference.Path?
    /// The zone of the value these references belong to, as the database stores it, or `nil` for a value made in code,
    /// which a context finds where it inserted the value, else in `Zone.default`.
    let zone: JSONRepresentation?
    /// The value these references belong to, as it was when its property was read, so that a context that has none of
    /// it, being new or deleted here or elsewhere, inserts it again with the first reference added to it.
    private(set) var holder: (any Encodable & Sendable)?
    /// When a context read `ids`, or `nil` when none did, so that context reads them again only after a write.
    let read: Read?

    /// When a context read references: `Database.changes`, the context, and how many times its drafts had changed.
    typealias Read = (changes: Int, context: ObjectIdentifier, drafts: Int)

    /// `ids`, in the order they were added, of `source` in `zone`, read by a context at `read`.
    init(_ ids: [Target.ID] = [], source: Relationship.Reference.Path? = nil, zone: JSONRepresentation? = nil, read: Read? = nil) {
        self.ids = ids
        self.source = source
        self.zone = zone
        self.read = read
    }

    /// The references among `references` naming `source` at either end, in `zone`, in the order they were added, read
    /// by a context at `read`. One whose other id is not a `Target.ID` is left out.
    init(_ references: [Relationship.Reference], from source: Relationship.Reference.Path, zone: JSONRepresentation?, read: Read? = nil) {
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
        self.init(found.compactMap { try? decoder.decode(Target.ID.self, from: Data($0.id.utf8)) }, source: source, zone: zone, read: read)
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

    /// These references' address alone: the value they belong to, its zone and the value itself, with no ids and no
    /// read, so a context reads them afresh, as `@Relationships` and `@Relationship` hold them.
    var address: Self {
        var address = Self(source: source, zone: zone)
        address.holder = holder
        return address
    }

    public var startIndex: Int { ids.startIndex }

    public var endIndex: Int { ids.endIndex }

    /// The reference to the target at `position`, which knows this list, so a view given it alone reads and edits that
    /// target.
    public subscript(position: Int) -> Reference<Target> { Reference(self, id: ids[position]) }
}

extension References {
    /// Compares the ids, the value they belong to and its zone.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ids == rhs.ids && lhs.source == rhs.source && lhs.zone == rhs.zone
    }

    /// Hashes the ids, the value they belong to and its zone.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(ids)
        hasher.combine(source)
        hasher.combine(zone)
    }
}

extension References: Sendable where Target.ID: Sendable {}

extension References: Encodable where Target.ID: Encodable {
    /// Writes the targets' ids, in order, as `Reference` writes its one, so a key path to a `@References` property finds
    /// the ids its placeholder holds, and a predicate on `note.tags` reads as a filter on `$._tags`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(ids)
    }
}
