import Foundation
public import Versioning

/// What a server calls one stored value: its type's name, its zone, and whatever else the server needs to find it.
///
/// The database stores the whole identifier as JSON with sorted keys and no `null` fields, so a field that is `nil`
/// reads the same as one that is absent. An identifier type may therefore gain optional fields without losing what is
/// stored, such as a server moving from `DefaultZone` to `String?` zones.
public protocol DatabaseIdentifier<Zone>: Hashable, Codable, Sendable {
    /// What names a zone, a group of values a server keeps, shares and removes together.
    ///
    /// `DefaultZone` means a server without zones. An optional zone, such as `String?`, has a default zone, `nil`,
    /// and any other zone, such as `String`, must always be named.
    associatedtype Zone: Hashable & Codable & Sendable = DefaultZone

    /// The registered type's name, such as `"Note"`.
    var type: String { get }

    /// The value's zone.
    var zone: Zone { get }

    /// The identifier of the value of `type` whose `Identifiable.id` is `id`, in `zone`.
    init(type: String, id: some Hashable & Codable & Sendable, zone: Zone)
}

/// The zone of a server without zones: its only value is `.default`, and it is stored as absent.
public enum DefaultZone: Hashable, Codable, Sendable {
    case `default`

    /// Reads `null`, the only way a default zone is written.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard container.decodeNil() else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "A default zone is always null.")
        }
        self = .default
    }

    /// Writes `null`, so the database stores the zone as absent.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

/// An identifier made of a type's name, the value's `Identifiable.id` as JSON, and its zone.
public struct RecordID<Zone: Hashable & Codable & Sendable>: DatabaseIdentifier {
    public let type: String
    /// The value's `Identifiable.id`, as JSON.
    public let id: JSONRepresentation
    public let zone: Zone

    /// - Precondition: `id` encodes as JSON.
    public init(type: String, id: some Hashable & Codable & Sendable, zone: Zone) {
        self.type = type
        self.id = JSONRepresentation(identifier: id)
        self.zone = zone
    }

    /// Reads a missing `zone` as the default zone, since the database stores a default zone as absent.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        id = try container.decode(JSONRepresentation.self, forKey: .id)
        zone = try container.decodeZone(Zone.self, forKey: .zone)
    }

    private enum CodingKeys: String, CodingKey {
        case type, id, zone
    }
}

extension KeyedDecodingContainer {
    /// The zone under `key`, or the default zone when it is missing or `null` and `Zone` is `DefaultZone` or optional.
    ///
    /// The database stores a default zone as absent, so an identifier decodes its zone with this.
    public func decodeZone<Zone: Decodable>(_ type: Zone.Type, forKey key: Key) throws -> Zone {
        if let zone = try decodeIfPresent(type, forKey: key) { return zone }
        if let zone = DefaultZone.default as? Zone { return zone }
        if let empty = (type as? any ExpressibleByNilLiteral.Type)?.init(nilLiteral: ()) as? Zone { return empty }
        throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "A zone that is not optional is missing."))
    }
}

extension DatabaseIdentifier {
    /// The identifier as stored: JSON with sorted keys and no `null` fields.
    var text: String { JSONRepresentation(identifier: self).text }

    /// The identifier stored as `text`, or `nil` when it cannot be read as this type.
    init?(text: String) {
        guard let identifier = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) else { return nil }
        self = identifier
    }
}

extension JSONRepresentation {
    /// `value` as JSON.
    ///
    /// - Precondition: `value` encodes as JSON.
    init(identifier value: some Encodable) {
        do { try self.init(value) } catch { preconditionFailure("Cannot encode \(type(of: value)): \(error)") }
    }

    /// This value as canonical JSON text: object keys sorted, `null` object fields left out, and `/` unescaped, so
    /// equal values always have equal text.
    var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(withoutNulls) else { preconditionFailure("Cannot encode \(self)") }
        return String(decoding: data, as: UTF8.self)
    }

    /// This value with every `null` object field left out, at every depth.
    private var withoutNulls: JSONRepresentation {
        switch self {
        case .object(let object): .object(object.filter { $0.value != .null }.map { (key: $0.key, value: $0.value.withoutNulls) })
        case .array(let array): .array(array.map(\.withoutNulls))
        default: self
        }
    }
}
