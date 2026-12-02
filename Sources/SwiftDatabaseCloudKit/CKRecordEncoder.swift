#if canImport(CloudKit)
public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

/// Encodes a stored row as a CloudKit record whose fields are the value's own top-level keys, the way `JSONEncoder`
/// encodes a value as JSON.
///
/// Each key the row's registered type declares becomes a field of the nearest CloudKit type, read from its schema:
///
/// | Schema | Field |
/// |---|---|
/// | `boolean` | `Int64`, `0` or `1` |
/// | `integer`, including `Int` raw-value enums | `Int64` |
/// | `number` | `Double` |
/// | `number(format: .date)`, a `Date` | `Double`, or Date/Time with `.timestamp` |
/// | `number(format: .decimal)`, a `Decimal` | `String` of its exact text, or `Double` with `.double` |
/// | `string`, including `UUID`, `URL` and `String` raw-value enums | `String` |
/// | `string(format: .base64)`, `Data` | `Bytes` |
/// | `array` or `set` of any of the above | a list of that type |
///
/// Every other key goes in one `json` field, a JSON object of just those keys: a nested object or list, a key the
/// type does not declare, a value with no field type, such as an integer beyond `Int64`, and a name CloudKit refuses
/// or keeps for itself. A field wins over a `json` entry of the same name.
///
/// A row with a tag restores its record from the tag's system fields, and sets only the keys its `revert` names,
/// so CloudKit sends only what changed and keeps any field another client wrote. A key that is gone, such as an
/// optional now `nil`, is set to `nil`. A row without a tag, or without a `revert`, sets every key it has.
public struct CKRecordEncoder: Sendable {
    /// How a `Date`, a number whose schema format is `.date`, is written.
    public enum DateEncodingStrategy: Sendable {
        /// As `JSONEncoder` writes it by default: a `Double` of seconds since 2001-01-01, so it round-trips exactly.
        case deferredToDate
        /// As a CloudKit Date/Time field, which CloudKit can sort and query. CloudKit keeps it to the millisecond.
        case timestamp
    }

    /// How a `Decimal`, a number whose schema format is `.decimal`, is written. CloudKit has no decimal type.
    public enum DecimalEncodingStrategy: Sendable {
        /// As a `String` of its exact text, such as `0.1`, so it round-trips exactly. CloudKit compares it as text.
        case string
        /// As a `Double`, which CloudKit can sort and query, rounded to about 15 significant digits.
        case double
    }

    /// How a `Date` is written. The default, `.deferredToDate`, round-trips exactly.
    public var dateEncodingStrategy: DateEncodingStrategy = .deferredToDate
    /// How a `Decimal` is written. The default, `.string`, round-trips exactly.
    public var decimalEncodingStrategy: DecimalEncodingStrategy = .string
    /// Each registered type's schema, by type name, such as a database's `schemas`.
    public let schemas: [String: JSONSchema]

    public init(schemas: [String: JSONSchema]) {
        self.schemas = schemas
    }

    /// The record that saves `row` in `zoneID`, named `<type>:<id as JSON>`. A removal, or JSON that is not an
    /// object, sets no fields.
    public func encode<Server: SyncableServer>(row: Database<Server>.Row, in zoneID: CKRecordZone.ID = CKRecordZone.default().zoneID) -> CKRecord {
        let recordID = CKRecord.ID(recordName: row.id.recordName, zoneID: zoneID)
        let restored = row.tag.flatMap(CKRecord.init(systemFields:)).flatMap { $0.recordID == recordID && $0.recordType == row.id.type ? $0 : nil }
        let record = restored ?? CKRecord(recordType: row.id.type, recordID: recordID)
        guard let json = row.json, case .object(let pairs)? = try? JSONDecoder().decode(JSONRepresentation.self, from: json) else {
            return record
        }

        let properties = schemas[row.id.type]?.properties ?? [:]
        var fields: [String: any CKRecordValue] = [:], others: JSONRepresentation.Object = []
        for (key, value) in pairs {
            if Self.isFieldName(key), let schema = properties[key], let field = field(value, as: schema) {
                fields[key] = field
            } else {
                others.append((key: key, value: value))
            }
        }

        guard restored != nil, let changed = row.revert?.keys else {
            for (key, field) in fields { record[key] = field }
            record["json"] = Self.text(others)
            return record
        }
        // A key that has a field type, or is gone, clears its field when it has no field now. Any key without a
        // field now rewrites `json`, which also drops an entry the key no longer needs.
        var rewritesJSON = false
        for key in changed {
            if let field = fields[key] {
                record[key] = field
                continue
            }
            if Self.isFieldName(key), properties[key]?.hasFieldType == true || !pairs.contains(where: { $0.key == key }) {
                record[key] = nil
            }
            rewritesJSON = true
        }
        if rewritesJSON { record["json"] = Self.text(others) }
        return record
    }
}

private extension CKRecordEncoder {
    /// Names CloudKit keeps for a record's own properties, and the `json` field.
    static let reserved: Set<String> = [
        "creationDate", "creatorUserRecordID", "json", "lastModifiedUserRecordID", "modificationDate", "modifiedByDevice",
        "parent", "recordChangeTag", "recordID", "recordName", "recordType", "share",
    ]

    /// Whether CloudKit accepts `key` as a field name: an ASCII letter, then letters, digits and underscores, at most
    /// 255 in all, and not a name it keeps for itself.
    static func isFieldName(_ key: String) -> Bool {
        guard let first = key.first, first.isASCII, first.isLetter, key.utf8.count <= 255, !reserved.contains(key) else { return false }
        return key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// `others` as JSON text with sorted keys, or `nil` when there are none.
    static func text(_ others: JSONRepresentation.Object) -> NSString? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard !others.isEmpty, let data = try? encoder.encode(JSONRepresentation.object(others)) else { return nil }
        return String(decoding: data, as: UTF8.self) as NSString
    }

    /// The field for `value` under `schema`, or `nil` when CloudKit has no field type for it.
    func field(_ value: JSONRepresentation, as schema: JSONSchema) -> (any CKRecordValue)? {
        switch (schema, value) {
        case (.optional(let wrapped), _):
            return field(value, as: wrapped)
        case let (.array(items), .array(elements)), let (.set(items), .array(elements)):
            let fields = elements.compactMap { scalar($0, as: items) }
            return fields.count == elements.count ? fields as NSArray : nil
        default:
            return scalar(value, as: schema)
        }
    }

    /// The field for a single `value` under `schema`, or `nil` when CloudKit has no field type for it.
    func scalar(_ value: JSONRepresentation, as schema: JSONSchema) -> (any CKRecordValue)? {
        switch (schema, value) {
        case (.boolean, .bool(let flag)):
            NSNumber(value: Int64(flag ? 1 : 0))
        case (.integer, .number(let text)):
            (Int64(text) ?? Double(text).flatMap { Int64(exactly: $0) }).map { NSNumber(value: $0) }
        case (.number(.some(.date)), .number(let text)) where dateEncodingStrategy == .timestamp:
            Double(text).map { NSDate(timeIntervalSinceReferenceDate: $0) }
        case (.number(.some(.decimal)), .number(let text)) where decimalEncodingStrategy == .string:
            text as NSString
        case (.number, .number(let text)):
            Double(text).map { NSNumber(value: $0) }
        case (.string(_, .some(.base64), _), .string(let text)):
            Data(base64Encoded: text).map { $0 as NSData }
        case (.string, .string(let text)):
            text as NSString
        default:
            nil
        }
    }
}

extension JSONSchema {
    /// Whether CloudKit has a field type for values of this schema: a scalar, or a list of scalars.
    var hasFieldType: Bool {
        switch self {
        case .optional(let wrapped): wrapped.hasFieldType
        case .array(let items), .set(let items): items.isScalar
        default: isScalar
        }
    }

    var isScalar: Bool {
        switch self {
        case .boolean, .integer, .number, .string: true
        default: false
        }
    }

    /// An object's schema for each property, by name, or `nil` when it is not an object.
    var properties: [String: JSONSchema]? {
        guard case .object(let properties, _) = self else { return nil }
        return Dictionary(properties.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
    }
}

private extension JSONDifference {
    /// The top-level keys the difference changes, or `nil` when it changes the whole value, such as one never synced.
    var keys: Set<String>? {
        var keys: Set<String> = []
        for change in self {
            switch change {
            case .insert(let path, _, _), .remove(let path, _, _):
                guard case .key(let key)? = path.first else { return nil }
                keys.insert(key)
            }
        }
        return keys
    }
}

extension Database.Row.ID {
    /// The name of the record that holds this value: `<type>:<id as JSON>`, since record names are unique across every
    /// record type in a zone.
    var recordName: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(id)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        return "\(type):\(json)"
    }

    /// The identifier `recordName` names for a record of `type` in `zone`, or `nil` when it is not
    /// `<type>:<id as JSON>`, such as a zone's share.
    init?(recordName: String, type: String, zone: Server.Zone) {
        guard recordName.hasPrefix(type + ":"),
              let id = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(recordName.dropFirst(type.count + 1).utf8))
        else { return nil }
        self.init(type: type, id: id, zone: zone)
    }
}
#endif
