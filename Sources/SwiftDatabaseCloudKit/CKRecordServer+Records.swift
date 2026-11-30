#if canImport(CloudKit)
import CloudKit
import Foundation
import SwiftDatabase
import Versioning

extension CKRecordServer {
    /// The name of the user's own zone the app names `nil`.
    static let defaultZoneName = "SwiftDatabase"
    /// The most bytes of JSON kept in a record's `json` field. Larger JSON is sent as a `jsonAsset` file, since a
    /// record holds at most 1 MB.
    static let largestField = 512 * 1024

    /// The CloudKit zone the app names `zone`.
    static func zoneID(for zone: ZoneID?) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zone?.name ?? defaultZoneName, ownerName: zone?.owner ?? CKCurrentUserDefaultName)
    }

    /// The zone the app names for `zoneID`: `nil` for the default zone.
    static func zone(for zoneID: CKRecordZone.ID) -> ZoneID? {
        let owner = zoneID.isOwn ? nil : zoneID.ownerName
        if owner == nil, zoneID.zoneName == defaultZoneName { return nil }
        return ZoneID(name: zoneID.zoneName, owner: owner)
    }

    /// The record ID for `id`: `<type>:<id as JSON>` in its zone, since record names are unique across every record
    /// type in a zone.
    static func recordID(for id: Identifier) -> CKRecord.ID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(id.id)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        return CKRecord.ID(recordName: "\(id.type):\(json)", zoneID: zoneID(for: id.zone))
    }

    /// The identifier `recordID` names, or `nil` when it is not one of ours, such as a zone's share.
    static func identifier(for recordID: CKRecord.ID) -> Identifier? {
        let name = recordID.recordName
        guard let separator = name.firstIndex(of: ":"),
              let id = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(name[name.index(after: separator)...].utf8))
        else { return nil }
        return Identifier(type: String(name[..<separator]), id: id, zone: zone(for: recordID.zoneID))
    }

    /// The row `record` brings: its JSON, from its `json` field or its `jsonAsset` file, with its system fields as
    /// the tag. A record not named for its type is not one of ours, so it brings nothing.
    static func row(from record: CKRecord) -> Row? {
        guard let id = identifier(for: record.recordID), id.type == record.recordType else { return nil }
        return Row(id: id, json: json(of: record) ?? Data(), tag: record.systemFields)
    }

    /// The JSON `record` holds, in its `json` field or its `jsonAsset` file, or `nil` when it holds none.
    static func json(of record: CKRecord) -> Data? {
        if let text = record.encryptedValues["json"] as? String { return Data(text.utf8) }
        return (record["jsonAsset"] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
    }

    /// The record that saves `row`: the one its tag restores, so CloudKit can tell whether the server changed it
    /// since, or a new record when it has none. JSON over `largestField` is written to a file in `directory`, which
    /// the record sends as its `jsonAsset`.
    ///
    /// Only the record's own two fields are set, so any field another app added is kept on the server.
    static func record(for row: Row, spillingTo directory: URL) -> CKRecord {
        let recordID = recordID(for: row.id)
        let restored = row.tag.flatMap(CKRecord.init(systemFields:)).flatMap { $0.recordID == recordID && $0.recordType == row.id.type ? $0 : nil }
        let record = restored ?? CKRecord(recordType: row.id.type, recordID: recordID)
        let json = row.json ?? Data()
        if json.count > largestField, let file = try? write(json, in: directory) {
            record.encryptedValues["json"] = nil
            record["jsonAsset"] = CKAsset(fileURL: file)
        } else {
            record.encryptedValues["json"] = String(decoding: json, as: UTF8.self)
            record["jsonAsset"] = nil
        }
        return record
    }

    /// Writes `json` to a new file in `directory`, and returns it.
    private static func write(_ json: Data, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: UUID().uuidString + ".json")
        try json.write(to: file)
        return file
    }
}
#endif
