import Foundation
import Versioning

/// A read-only reference to one value of `Target`, held by a ``Relationship/Reference`` row rather than inside its
/// holder's JSON: the element of a `@Reference` or `@References` property.
///
/// ```swift
/// note.folder?.id     // Folder.ID
/// note.tags.map(\.id) // [Tag.ID], in the order they were added
/// ```
///
/// Only the database makes one. Equality and hashing compare the target's id, and sorting follows when each reference
/// was made.
public struct Reference<Target: Identifiable>: Identifiable, Hashable, Comparable where Target.ID: Decodable {
    /// The stored reference this reference reads, so removing the reference deletes that row.
    let value: Relationship.Reference
    /// The reference's path that is not the holder's: the target's.
    private let other: Relationship.Reference.Path
    /// The zone of the value holding this reference, and so of its target, since references never cross zones, as the
    /// database stores it, or `nil` when it was not fetched.
    let zone: JSONRepresentation?

    /// The reference from `holder` in `zone` along `reference`, to its other path.
    ///
    /// - Throws: `DecodingError` when `holder` is not one of the reference's paths, or the other path's id is not a
    ///   `Target.ID`.
    init(_ reference: Relationship.Reference, holder: Relationship.Reference.Path, zone: JSONRepresentation? = nil) throws {
        let other: Relationship.Reference.Path
        if holder == reference.source {
            other = reference.target
        } else if holder == reference.target {
            other = reference.source
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "\(holder.name) is not a path in this reference."))
        }
        _ = try JSONDecoder().decode(Target.ID.self, from: Data(other.id.utf8))
        value = reference
        self.other = other
        self.zone = zone
    }

    /// The target's id.
    public var id: Target.ID {
        // Making the reference checked that this decodes, so it cannot fail.
        try! JSONDecoder().decode(Target.ID.self, from: Data(other.id.utf8))
    }
}

extension Reference {
    /// Compares the targets' ids.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.other.id == rhs.other.id
    }

    /// Hashes the target's id.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(other.id)
    }

    /// The order the references were made in, then the targets' ids.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        let (left, right) = (lhs.value.timestamp, rhs.value.timestamp)
        return left != right ? left < right : lhs.other.id < rhs.other.id
    }
}

extension Reference: Sendable {}

extension Reference: Encodable where Target.ID: Encodable {
    /// Writes the target's id, so a key path to a relationship finds the ids its placeholder holds, and a predicate on
    /// `note.tags` reads as a filter on `$._tags`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}
