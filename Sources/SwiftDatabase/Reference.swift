public import Foundation

/// A read-only link to one value of `Target`, held by a relation row rather than inside its holder's JSON.
///
/// ```swift
/// struct Note: Codable, Hashable {
///     @Reference(Folder.self) var folder: Reference<Folder>?
///     @References(Tag.self) var tags: [Reference<Tag>]
/// }
///
/// note.folder?.id     // Folder.ID
/// note.tags.map(\.id) // [Tag.ID], in order
/// ```
///
/// It is both the wrapper for a link to one value and each element of ``References``. The wrapper starts empty and
/// reads as `nil` until the database fills it, so an empty reference is never handed out.
///
/// It is never encoded, so it never reaches the holder's JSON, its schema or a server, and it is empty whenever a
/// value is decoded. Equality and hashing compare the target's id, and sorting follows the holder's order, with
/// unordered references last.
@propertyWrapper
public struct Reference<Target: Identifiable>: Identifiable, Hashable, Comparable where Target.ID: Decodable {
    /// The partner holding this reference, then the partner it points to, or `nil` while the wrapper is empty.
    private let partners: (from: Relation.Partner, to: Relation.Partner)?

    /// An empty reference to a value of `target`.
    public init(_ target: Target.Type) {
        partners = nil
    }

    /// The reference from `holder` along `relation`, to the relation's other partner.
    ///
    /// - Throws: `DecodingError` when `holder` is not one of the relation's partners, or the other partner's id is
    ///   not a `Target.ID`.
    init(_ relation: Relation, holder: Relation.Partner) throws {
        guard let from = relation.partners.first(where: { $0 == holder }),
              let to = relation.partners.first(where: { $0 != holder }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "\(holder.name) is not a partner in this relation."))
        }
        _ = try JSONDecoder().decode(Target.ID.self, from: Data(to.id.utf8))
        partners = (from, to)
    }

    /// This reference, or `nil` while it is empty.
    public var wrappedValue: Self? {
        partners == nil ? nil : self
    }

    /// The target's id.
    public var id: Target.ID {
        // Making the reference checked that this decodes, so it cannot fail.
        try! JSONDecoder().decode(Target.ID.self, from: Data(link.to.id.utf8))
    }

    /// The side holding this reference, such as `"Note.tags"`.
    public var from: String { link.from.name }

    /// The side the target holds, such as `"Tag.notes"`, as the relation was written. A target that declares nothing
    /// back is named by its type alone, such as `"Tag"`.
    public var to: String { link.to.name }

    /// The relation this reference reads, so removing it deletes that row.
    var relation: Relation { Relation(link.from, link.to) }

    /// Both partners. Only a reference the database filled reaches this.
    private var link: (from: Relation.Partner, to: Relation.Partner) {
        guard let partners else { preconditionFailure("An empty reference is never handed out.") }
        return partners
    }
}

extension Reference {
    /// Compares the targets' ids.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.partners?.to.id == rhs.partners?.to.id
    }

    /// Hashes the target's id.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(partners?.to.id)
    }

    /// The holder's order, with unordered references last, then the targets' ids.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.order < rhs.order
    }

    private var order: (Int, Int, String) {
        let rank = partners?.from.rank
        return (rank == nil ? 1 : 0, rank ?? 0, partners?.to.id ?? "")
    }
}

extension Reference: Sendable {}

extension Reference: Codable {
    /// Always empty, whatever the decoder holds.
    public init(from decoder: any Decoder) throws {
        partners = nil
    }

    /// Writes `null`. A keyed container leaves the property out instead.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

// Synthesized `Codable` calls these instead of the generic methods, so a reference is never read or written.
extension KeyedDecodingContainer {
    public func decode<Target>(_ type: Reference<Target>.Type, forKey key: Key) throws -> Reference<Target> {
        Reference(Target.self)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Target>(_ value: Reference<Target>, forKey key: Key) throws {}
}
