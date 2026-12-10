import Foundation
public import Versioning

extension Database.Snapshot {
    /// The address of one stored value: its type's name, its `Identifiable.id` as JSON, and its zone.
    ///
    /// The database stores it as JSON with sorted keys and no `null` fields.
    public struct ID: Hashable, Codable, Sendable {
        /// The registered type's name, such as `"Note"`.
        public let type: String
        /// The value's `Identifiable.id`, as JSON.
        public let id: JSONRepresentation
        /// The value's zone.
        public let zone: Zone

        /// The address of the value of `type` whose `Identifiable.id` is `id`, in `zone`.
        ///
        /// - Precondition: `id` encodes as JSON.
        public init(type: String, id: some Hashable & Codable & Sendable, zone: Zone) {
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
        public init<T: Identifiable>(_ type: T.Type, id: T.ID, zone: Zone = .default) where T.ID: Codable & Sendable {
            self.init(type: String(describing: type), id: id, zone: zone)
        }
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
