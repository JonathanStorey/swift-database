public import Foundation
public import Versioning

/// What a server calls one stored value: its type's name plus whatever else the server needs to find it.
///
/// The database stores the whole identifier as JSON with sorted keys and no `null` fields, so an optional field that
/// is `nil` reads the same as one that is absent. An identifier type may therefore gain optional fields without
/// losing what is stored, such as a server moving from `RecordID` to `ZonedRecordID`.
public protocol DatabaseIdentifier: Hashable, Codable, Sendable {
    /// The registered type's name, such as `"Note"`.
    var type: String { get }

    /// The identifier of the value of `type` whose `Identifiable.id` is `id`.
    ///
    /// The identifier decides what it reads from `id`, such as a zone kept inside it.
    init(type: String, id: some Hashable & Codable & Sendable)
}

/// An identifier that also names a zone, a group of values a server keeps, shares and removes together.
///
/// A database whose server uses one gains `remove(zone:)`.
public protocol ZonedIdentifier: DatabaseIdentifier {
    associatedtype Zone: Hashable & Codable & Sendable

    /// The value's zone, or `nil` for the default zone.
    var zone: Zone? { get }
}

/// An identifier made of a type's name and the value's `id`, as JSON.
public struct RecordID: DatabaseIdentifier {
    public let type: String
    /// The value's `Identifiable.id`, as JSON.
    public let id: JSONRepresentation

    /// - Precondition: `id` encodes as JSON.
    public init(type: String, id: some Hashable & Codable & Sendable) {
        self.type = type
        self.id = JSONRepresentation(identifier: id)
    }
}

/// An identifier made of a type's name, the value's `id`, as JSON, and the zone named by the id's `zone` field.
///
/// An id that is an object with a `zone` field, such as `struct NoteID: Hashable, Codable { var zone: String?; var
/// name: String }`, puts the value in that zone. Any other id, such as a `String` or a `UUID`, puts it in the
/// default zone.
public struct ZonedRecordID<Zone: Hashable & Codable & Sendable>: ZonedIdentifier {
    public let type: String
    /// The value's `Identifiable.id`, as JSON.
    public let id: JSONRepresentation
    public let zone: Zone?

    /// - Precondition: `id` encodes as JSON.
    public init(type: String, id: some Hashable & Codable & Sendable) {
        self.type = type
        self.id = JSONRepresentation(identifier: id)
        zone = self.id["zone"].flatMap { try? $0.decode(Zone.self) }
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
