#if canImport(CloudKit)
import CloudKit
import Foundation
import SwiftDatabase
import Versioning

extension CKRecordServer {
    /// The name of the user's own zone the app names `nil`.
    static let defaultZoneName = "SwiftDatabase"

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
    static func recordID(for id: Row.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.recordName, zoneID: zoneID(for: id.zone))
    }

    /// The identifier `recordID` names, or `nil` when it is not one of ours, such as a zone's share.
    static func identifier(for recordID: CKRecord.ID) -> Row.ID? {
        let name = recordID.recordName
        guard let separator = name.firstIndex(of: ":"),
              let id = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(name[name.index(after: separator)...].utf8))
        else { return nil }
        return Row.ID(type: String(name[..<separator]), id: id, zone: zone(for: recordID.zoneID))
    }
}
#endif
