#if canImport(CloudKit)
import CloudKit
import Foundation
import SwiftDatabase
@testable import SwiftDatabaseCloudKit
import Testing

/// The record and zone mapping, which runs without a CloudKit container or network.
struct CKRecordServerTests {
    typealias Row = Database<CKRecordServer>.Row

    let json = Data(#"{"id":"42","title":"A"}"#.utf8)

    func id(_ key: String = "42", in zone: CKRecordServer.ZoneID? = nil) -> Row.ID {
        Row.ID(type: "Note", id: key, zone: zone)
    }

    @Test func theDefaultZoneIsTheUsersOwnSwiftDatabaseZone() {
        let zoneID = CKRecordServer.zoneID(for: nil)
        #expect(zoneID.zoneName == "SwiftDatabase")
        #expect(zoneID.ownerName == CKCurrentUserDefaultName)
        #expect(zoneID.isOwn)
        #expect(CKRecordServer.zone(for: zoneID) == nil)
    }

    @Test func ownAndSharedZonesRoundTrip() {
        let own = CKRecordServer.ZoneID(name: "Work")
        let shared = CKRecordServer.ZoneID(name: "SwiftDatabase", owner: "_abc")
        #expect(CKRecordServer.zone(for: CKRecordServer.zoneID(for: own)) == own)
        #expect(CKRecordServer.zone(for: CKRecordServer.zoneID(for: shared)) == shared)
        #expect(CKRecordServer.zoneID(for: own).key == "private")
        #expect(CKRecordServer.zoneID(for: shared).key == "shared")
    }

    @Test func recordsAreNamedByTypeAndIDInTheirZone() throws {
        let zone = CKRecordServer.ZoneID(name: "Work", owner: "_abc")
        let recordID = CKRecordServer.recordID(for: id(in: zone))
        #expect(recordID.recordName == #"Note:"42""#)
        #expect(recordID.zoneID == CKRecordZone.ID(zoneName: "Work", ownerName: "_abc"))
        #expect(CKRecordServer.identifier(for: recordID) == id(in: zone))
    }

    @Test func aZonesShareIsNotAValue() {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: CKRecordServer.zoneID(for: nil))
        #expect(CKRecordServer.identifier(for: shareID) == nil)
        let share: Row? = CKRecordDecoder(schemas: [:]).decode(CKShare(recordZoneID: CKRecordServer.zoneID(for: nil)), in: nil)
        #expect(share == nil)
    }

    @Test func aValueRoundTripsThroughItsFieldsInItsZone() throws {
        let zone = CKRecordServer.ZoneID(name: "Groceries", owner: "_abc")
        let record = CKRecordEncoder(schemas: [:]).encode(row: Row(id: id(in: zone), json: json, tag: nil), in: CKRecordServer.zoneID(for: zone))
        #expect(record.recordType == "Note")
        #expect(record.recordID == CKRecordServer.recordID(for: id(in: zone)))
        let decoded: Row? = CKRecordDecoder(schemas: [:]).decode(record, in: CKRecordServer.zone(for: record.recordID.zoneID))
        let row = try #require(decoded)
        #expect(row.id == id(in: zone))
        #expect(row.json == json)
        #expect(CKRecord(systemFields: try #require(row.tag))?.recordID == record.recordID)
    }

    @Test func aTagRestoresTheRecordItWasTakenFrom() {
        let original = CKRecord(recordType: "Note", recordID: CKRecordServer.recordID(for: id()))
        let encoder = CKRecordEncoder(schemas: [:]), zoneID = CKRecordServer.zoneID(for: nil)
        let record = encoder.encode(row: Row(id: id(), json: json, tag: original.systemFields), in: zoneID)
        #expect(record.recordID == original.recordID)
        #expect(record.creationDate == original.creationDate)
        let other = CKRecord(recordType: "Note", recordID: CKRecordServer.recordID(for: id("7")))
        #expect(encoder.encode(row: Row(id: id(), json: json, tag: other.systemFields), in: zoneID).recordID.recordName == #"Note:"42""#)
    }
}
#endif
