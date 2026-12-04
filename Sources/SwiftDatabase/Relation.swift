import Foundation
import Versioning

/// One link a relationship makes: exactly two partners, each a value and the side of the relationship it holds.
///
/// Every cardinality is a set of relations. A one-to-one, one-to-many or many-to-many relationship differs only in
/// how many relations each value takes part in. The id is a digest of both partners' names and ids, so the same link
/// always makes the same row, whichever side made it. Only a partner's rank changes; a relation is otherwise created
/// or removed whole.
///
/// The database registers it under the reserved type name `Relation`. The partners are written sorted by name, then
/// by id, so the same relation always encodes the same JSON and each side keeps its place, even when both partners
/// hold one side, as in a relationship of a type with itself.
struct Relation: Codable, Identifiable {
    /// One value in a relation, and the side of the relationship it holds.
    struct Partner: Codable, Hashable {
        /// The side, such as `"Note.tags"`.
        let name: String
        /// The id of the value holding that side, as canonical JSON text, so a schema can record it and an index
        /// can match it exactly, whatever the key order of a composite id.
        let id: String
        /// This relation's place in that value's list, when the side is ordered. Only its relation sets it.
        fileprivate(set) var rank: Int?

        /// The partner holding the side `name` with the value whose id is `id`, at `rank` when the side is ordered.
        init(name: String, id: JSONRepresentation, rank: Int? = nil) {
            self.name = name
            self.id = id.text
            self.rank = rank
        }

        /// A partner is its name and id, so a rank change replaces it in a set rather than adding one.
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name && lhs.id == rhs.id }

        func hash(into hasher: inout Hasher) {
            hasher.combine(name)
            hasher.combine(id)
        }
    }

    /// The type name the database keeps for relations, which no registered type may use.
    static let typeName = "Relation"

    /// A digest of both partners' names and ids.
    let id: UUID
    /// Two partners. Only their ranks change.
    private(set) var partners: Set<Partner>

    /// The relation between `first` and `second`.
    ///
    /// - Precondition: `first` and `second` differ in name or id.
    init(_ first: Partner, _ second: Partner) {
        precondition(first != second, "A relation links two different partners.")
        partners = [first, second]
        id = partners.digest
    }
}

extension Relation {
    /// The rank of the partner named `name`, or `nil` when it has none or there is no such partner.
    func rank(for name: String) -> Int? {
        partners.first { $0.name == name }?.rank
    }

    /// Sets the rank of the partner named `name`, or of both when both hold that side.
    mutating func setRank(_ rank: Int?, for name: String) {
        for var partner in partners where partner.name == name {
            partner.rank = rank
            partners.update(with: partner)
        }
    }

    /// Reads one or two different partners and derives the id from them, so the id always matches its partners. The
    /// stored id is read only so the schema declares it.
    ///
    /// One partner reads too, since recording a schema decodes a single element of a list. Only a relation with two
    /// partners links anything, which whoever reads relations checks.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _ = try container.decode(UUID.self, forKey: .id)
        let partners = try container.decode([Partner].self, forKey: .partners)
        guard (1...2).contains(partners.count), Set(partners).count == partners.count else {
            throw DecodingError.dataCorruptedError(forKey: .partners, in: container, debugDescription: "A relation links two different partners.")
        }
        self.partners = Set(partners)
        id = self.partners.digest
    }

    /// Writes the id and the partners in order.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(partners.ordered, forKey: .partners)
    }

    private enum CodingKeys: String, CodingKey {
        case id, partners
    }
}

private extension Set<Relation.Partner> {
    /// The partners sorted by name, then by id.
    var ordered: [Relation.Partner] {
        sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    /// The checksum of the ordered names and ids as canonical JSON, leaving out ranks, as a `UUID`.
    var digest: UUID {
        let pairs = JSONRepresentation.array(ordered.map { .array([.string($0.name), .string($0.id)]) })
        return pairs.text.checksum(using: Digester(encoding: .bytes)).uuid
    }
}
