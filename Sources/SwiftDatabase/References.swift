public import Versioning

/// A list of references from the value holding it to values of `Target`, stored as the targets' own ids, in order, as
/// CloudKit's reference list.
///
/// ```swift
/// struct Note: Codable, Identifiable {
///     var id: UUID
///     @References(to: Tag.self) var tagIDs: [Tag.ID]                       // a removed tag leaves the list
///     @References(to: Part.self, .deleteSelf) var partIDs: [Part.ID]       // removed with any of its parts
/// }
/// ```
///
/// It follows `Reference` in every way but holding a list. It is read-only in Swift: a value built in code holds an
/// empty list, and only the database fills one. It encodes the ids alone, so the JSON holds `"tagIDs": ["T1", "T2"]`,
/// and its schema names the target's type and action. An empty list is left out of a keyed container, and a missing
/// key decodes as empty. Only a top-level property can hold references.
///
/// With `.deleteSelf`, removing any one target removes the value holding the list, as in CloudKit.
///
/// The projected value is each target's address, known once the value is fetched and `nil` before then, and for an
/// empty list, whose key is missing. Equality and hashing compare the ids alone.
@propertyWrapper
public struct References<Target: Identifiable, Action: ReferenceAction>: Sendable, JSONAnnotatable where Target.ID: Codable & Sendable {
    /// The targets' ids, in order.
    public let wrappedValue: [Target.ID]
    /// The zone of the value this was fetched with, as `Row.ID` stores it, or `nil` when it was not fetched.
    let zone: JSONRepresentation?

    /// Each target's address, in order, or `nil` when the value holding them was not fetched or the list is empty.
    public var projectedValue: [ID]? {
        guard let zone else { return nil }
        return wrappedValue.map { ID(id: $0, zone: zone) }
    }

    /// References to values of `target`, each of which leaves the list when its target is removed.
    public init(to target: Target.Type) where Action == Nullify {
        self.init(ids: [], zone: nil)
    }

    /// References to values of `target`, each of which takes `action` when its target is removed.
    public init(to target: Target.Type, _ action: Action) {
        self.init(ids: [], zone: nil)
    }

    init(ids: [Target.ID], zone: JSONRepresentation?) {
        wrappedValue = ids
        self.zone = zone
    }

    public static var annotations: Set<JSONAnnotation> {
        Reference<Target, Action>.annotations
    }

    /// The address of a target.
    public typealias ID = ReferenceID<Target>
}

extension References: Hashable {
    /// Compares the ids alone, so a fetched value equals the same value built in code.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.wrappedValue == rhs.wrappedValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(wrappedValue)
    }
}

extension References: Codable {
    /// The ids the decoder holds, with the zone the database passes while fetching.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let ids = container.decodeNil() ? [] : try container.decode([Target.ID].self)
        self.init(ids: ids, zone: decoder.userInfo[.zone] as? JSONRepresentation)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

// Synthesized `Codable` calls these instead of the generic methods, so an empty list is left out when encoding and
// is empty when its key is missing.
extension KeyedDecodingContainer {
    public func decode<Target, Action>(_ type: References<Target, Action>.Type, forKey key: Key) throws -> References<Target, Action> {
        if let references = try decodeIfPresent(type, forKey: key) { return references }
        return References(ids: [], zone: nil)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Target, Action>(_ value: References<Target, Action>, forKey key: Key) throws {
        guard !value.wrappedValue.isEmpty else { return }
        try encodeIfPresent(Optional(value), forKey: key)
    }
}
