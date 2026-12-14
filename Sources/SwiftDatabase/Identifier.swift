import Foundation
public import Versioning

extension Database.Snapshot {
    /// The address of one stored value: its type's name, its `Identifiable.id` as canonical JSON text, and its zone.
    ///
    /// It encodes as JSON with sorted keys and no `null` fields, its `id` as the JSON value itself, such as
    /// `{"id":42,"type":"Note","zone":"Default"}`.
    public struct ID: Hashable, Sendable {
        /// The registered type's name, such as `"Note"`.
        public let type: String
        /// The value's `Identifiable.id` as canonical JSON text, such as `42` or `"note-1"`: keys sorted, no `null`
        /// fields and `/` unescaped, so equal ids always have equal text. It is the `id` column itself, so a row read
        /// from the database needs no parsing, and two ids are equal exactly when the database says they are.
        public let id: String
        /// The value's zone.
        public let zone: Zone

        /// The address of the value of `type` whose `Identifiable.id` is `id`, in `zone`.
        ///
        /// - Precondition: `id` encodes as JSON.
        public init(type: String, id: some Hashable & Codable & Sendable, zone: Zone) {
            self.init(type: type, stored: JSONRepresentation(identifier: id).text, zone: zone)
        }

        /// The address of the value of `type` whose `Identifiable.id` is stored as `id`, its canonical JSON text, in
        /// `zone`, as the `id` column and each reference end hold it.
        init(type: String, stored id: String, zone: Zone) {
            self.type = type
            self.id = id
            self.zone = zone
        }

        /// The address of the value of `type` whose `Identifiable.id` is `id`, in `zone`, such as to find a value
        /// among a `Transaction`'s ids.
        ///
        /// ```swift
        /// if transaction.ids.contains(.init(Note.self, id: note.id)) { … }
        /// ```
        public init<T: Identifiable>(_ type: T.Type, id: T.ID, zone: Zone = .default) where T.ID: Codable & Sendable {
            self.init(type: String(describing: type), id: id, zone: zone)
        }
    }
}

extension Database.Snapshot.ID {
    /// The identifier as canonical JSON, keys sorted and no `null` fields, as logs and sorted lists of ids name it.
    package var text: String { JSONRepresentation(identifier: self).text }

    /// The value's `Identifiable.id` as JSON, for whatever reads it as a value rather than compares it, such as a
    /// predicate's constant or a server writing a record name.
    public var value: JSONRepresentation {
        guard let value = JSONRepresentation(text: id) else { preconditionFailure("\(id) is not JSON text.") }
        return value
    }

    /// The identifier `text` stores, or `nil` when it cannot be read.
    init?(text: String) {
        guard let identifier = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) else { return nil }
        self = identifier
    }

    /// The row's address, as its columns hold it.
    var key: Key {
        (zone.name, zone.owner ?? "", type, id)
    }

    /// The identifier whose address the columns `zone`, `owner`, `type` and `id` hold, starting at `index` of a
    /// row's `columns`, or `nil` when they cannot be read.
    init?(columns: [(any Sendable)?], at index: Int = 0) {
        guard columns.count >= index + 4, let name = columns[index] as? String, let owner = columns[index + 1] as? String,
              let type = columns[index + 2] as? String, let id = columns[index + 3] as? String else { return nil }
        self.init(type: type, stored: id, zone: Zone(name, owner: owner.isEmpty ? nil : owner))
    }

    /// The columns of a row's address, as a query selects them.
    static var columns: String { "zone, owner, type, id" }
}

/// Encoded with its `id` as the JSON value itself, not as a string of its text, as before ids were kept as text.
extension Database.Snapshot.ID: Codable {
    private enum CodingKeys: String, CodingKey { case type, id, zone }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(type: try container.decode(String.self, forKey: .type), stored: try container.decode(JSONRepresentation.self, forKey: .id).text,
                  zone: try container.decode(Zone.self, forKey: .zone))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(value, forKey: .id)
        try container.encode(zone, forKey: .zone)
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
