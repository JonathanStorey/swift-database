#if canImport(CloudKit)
public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

/// Decodes a CloudKit record into a row, reading each field back as the JSON `CKRecordEncoder` wrote it from.
///
/// Each field reads in its natural form: `Int64` and `Double` as numbers, `String` as a string, `Bytes` as base64
/// text, Date/Time as seconds since 2001-01-01, so both date strategies read the same, and a list element by element.
/// The `json` field's entries are added for every key without a field, since a field wins.
///
/// The row's registered type's schema settles what a field cannot say for itself: an `Int64` `0` or `1` under
/// `boolean` reads as `false` or `true`, and a `String` under `number(format: .decimal)` reads as its exact number.
/// Nothing is checked against the schema, so a field of another type, such as another version's, is read as it is,
/// and the database's own rules decide what to keep. System fields, assets, references and locations are not read.
public struct CKRecordDecoder: Sendable {
    /// Each registered type's schema, by type name, such as a database's `schemas`.
    public let schemas: [String: JSONSchema]

    public init(schemas: [String: JSONSchema]) {
        self.schemas = schemas
    }

    /// The row `record` brings in `zone`, with its system fields as the tag, or `nil` when the record is not named
    /// `<type>:<id as JSON>`, such as a zone's share.
    public func decode<Server: SyncableServer>(_ record: CKRecord, in zone: Server.Zone) -> Database<Server>.Row? {
        guard let id = Database<Server>.Row.ID(recordName: record.recordID.recordName, type: record.recordType, zone: zone) else {
            return nil
        }
        let properties = schemas[id.type]?.properties ?? [:]
        var object: [String: JSONRepresentation] = [:]
        if let text = record["json"] as? String,
           case .object(let pairs)? = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(text.utf8)) {
            for (key, value) in pairs { object[key] = value }
        }
        for key in record.allKeys() where key != "json" {
            if let field = record.object(forKey: key), let value = json(field, as: properties[key]) { object[key] = value }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try? encoder.encode(JSONRepresentation.object(object.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) }))
        return Database<Server>.Row(id: id, json: json, tag: record.systemFields)
    }

    /// The row `record` brings, for a server without zones.
    public func decode<Server: SyncableServer>(_ record: CKRecord) -> Database<Server>.Row? where Server.Zone == DefaultZone {
        decode(record, in: .default)
    }
}

private extension CKRecordDecoder {
    /// The JSON for `field` under `schema`, or `nil` when it has none, such as an asset.
    func json(_ field: any CKRecordValue, as schema: JSONSchema?) -> JSONRepresentation? {
        let schema = schema?.unwrapped
        guard let list = field as? NSArray else { return scalar(field, as: schema) }
        let items = schema?.items
        let elements = list.compactMap { ($0 as? any CKRecordValue).flatMap { scalar($0, as: items) } }
        return elements.count == list.count ? .array(elements) : nil
    }

    /// The JSON for a single `field` under `schema`, or `nil` when it has none.
    func scalar(_ field: any CKRecordValue, as schema: JSONSchema?) -> JSONRepresentation? {
        switch field {
        case let date as Date:
            return try? JSONRepresentation(date.timeIntervalSinceReferenceDate)
        case let data as Data:
            return .string(data.base64EncodedString())
        case let text as String:
            // Kept as text, since parsing it as a number would round it.
            if case .number(.some(.decimal))? = schema, text.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/) != nil {
                return .number(text)
            }
            return .string(text)
        case let number as NSNumber:
            if CFNumberIsFloatType(number as CFNumber) { return try? JSONRepresentation(number.doubleValue) }
            if case .boolean? = schema, number.int64Value == 0 || number.int64Value == 1 { return .bool(number.int64Value == 1) }
            return .number(String(number.int64Value))
        default:
            return nil
        }
    }
}

extension JSONSchema {
    /// The schema without an optional wrapper.
    var unwrapped: JSONSchema {
        if case .optional(let wrapped) = self { wrapped.unwrapped } else { self }
    }

    /// The schema of a list's elements, without an optional wrapper, or `nil` when it is not a list.
    var items: JSONSchema? {
        switch unwrapped {
        case .array(let items), .set(let items): items.unwrapped
        default: nil
        }
    }
}
#endif
