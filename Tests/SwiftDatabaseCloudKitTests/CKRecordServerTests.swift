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
    let files = FileManager.default.temporaryDirectory.appending(path: "CKRecordServerTests-\(UUID().uuidString)")

    func id(_ key: String = "42", in zone: CKRecordServer.ZoneID? = nil) -> CKRecordServer.Identifier {
        CKRecordServer.Identifier(type: "Note", id: key, zone: zone)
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
        #expect(CKRecordServer.row(from: CKShare(recordZoneID: CKRecordServer.zoneID(for: nil))) == nil)
    }

    @Test func aValueRoundTripsThroughItsEncryptedField() throws {
        let record = CKRecordServer.record(for: Row(id: id(), json: json, tag: nil), spillingTo: files)
        #expect(record.recordType == "Note")
        #expect(record.encryptedValues["json"] as? String == #"{"id":"42","title":"A"}"#)
        #expect(record["jsonAsset"] == nil)
        let row = try #require(CKRecordServer.row(from: record))
        #expect(row.id == id())
        #expect(row.json == json)
        #expect(CKRecord(systemFields: try #require(row.tag))?.recordID == record.recordID)
    }

    @Test func largeJSONTravelsAsAnAsset() throws {
        let large = Data(#"{"id":"42","title":"\#(String(repeating: "a", count: CKRecordServer.largestField))"}"#.utf8)
        let record = CKRecordServer.record(for: Row(id: id(), json: large, tag: nil), spillingTo: files)
        #expect(record.encryptedValues["json"] == nil)
        let asset = try #require(record["jsonAsset"] as? CKAsset)
        #expect(asset.fileURL?.path.hasPrefix(files.path) == true)
        #expect(CKRecordServer.row(from: record)?.json == large)
        try? FileManager.default.removeItem(at: files)
    }

    @Test func aTagRestoresTheRecordItWasTakenFrom() {
        let original = CKRecord(recordType: "Note", recordID: CKRecordServer.recordID(for: id()))
        let record = CKRecordServer.record(for: Row(id: id(), json: json, tag: original.systemFields), spillingTo: files)
        #expect(record.recordID == original.recordID)
        #expect(record.creationDate == original.creationDate)
        let other = CKRecord(recordType: "Note", recordID: CKRecordServer.recordID(for: id("7")))
        #expect(CKRecordServer.record(for: Row(id: id(), json: json, tag: other.systemFields), spillingTo: files).recordID.recordName == #"Note:"42""#)
    }
}
#endif
