import Foundation
public import Versioning

/// The zone of a server without zones: its only value is `.default`, also written `nil`, and it is stored as absent.
public enum DefaultZone: Hashable, Codable, Sendable, ExpressibleByNilLiteral {
    case `default`

    /// The default zone, so a call that leaves out its zone works for every server whose zones have a default.
    public init(nilLiteral: ()) {
        self = .default
    }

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

extension Database.Snapshot {
    /// The address of one stored value: its type's name, its `Identifiable.id` as JSON, and its zone.
    ///
    /// The database stores it as JSON with sorted keys and no `null` fields, so a zone that is `nil` or `.default`
    /// is stored as absent, and a server may move from `DefaultZone` to an optional zone without losing what is
    /// stored.
    public struct ID: Hashable, Codable, Sendable {
        /// The registered type's name, such as `"Note"`.
        public let type: String
        /// The value's `Identifiable.id`, as JSON.
        public let id: JSONRepresentation
        /// The value's zone.
        public let zone: Server.Zone

        /// The address of the value of `type` whose `Identifiable.id` is `id`, in `zone`.
        ///
        /// - Precondition: `id` encodes as JSON.
        public init(type: String, id: some Hashable & Codable & Sendable, zone: Server.Zone) {
            self.type = type
            self.id = JSONRepresentation(identifier: id)
            self.zone = zone
        }

        /// The address of the value of `type` whose `Identifiable.id` is `id`, in `zone`, such as to find a value
        /// among a `Transaction`'s ids.
        ///
        /// ```swift
        /// if transaction.ids.contains(.init(Note.self, id: note.id)) { … }
        /// ```
        public init<T: Identifiable>(_ type: T.Type, id: T.ID, zone: Server.Zone = Server.defaultZone) where T.ID: Codable & Sendable {
            self.init(type: String(describing: type), id: id, zone: zone)
        }

        /// Reads a missing `zone` as the default zone, since the database stores a default zone as absent.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = try container.decode(String.self, forKey: .type)
            id = try container.decode(JSONRepresentation.self, forKey: .id)
            zone = try container.decodeZone(Server.Zone.self, forKey: .zone)
        }

        private enum CodingKeys: String, CodingKey {
            case type, id, zone
        }
    }
}

private extension KeyedDecodingContainer {
    /// The zone stored under `key`, or the default zone, `nil`, when it is absent.
    func decodeZone<Zone: Decodable>(_ type: Zone.Type, forKey key: Key) throws -> Zone {
        if let zone = try decodeIfPresent(type, forKey: key) { return zone }
        if let empty = (type as? any ExpressibleByNilLiteral.Type)?.init(nilLiteral: ()) as? Zone { return empty }
        throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "A zone that is not optional is missing."))
    }
}

extension Database.Snapshot.ID {
    /// The text the database stores: JSON with sorted keys and no `null` fields.
    var text: String { JSONRepresentation(identifier: self).text }

    /// The identifier `text` stores, or `nil` when it cannot be read.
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
