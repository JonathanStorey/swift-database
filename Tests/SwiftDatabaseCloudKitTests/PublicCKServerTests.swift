#if canImport(CloudKit)
import CloudKit
import Foundation
import SwiftDatabase
@testable import SwiftDatabaseCloudKit
import Testing

/// The record mapping, which runs without a CloudKit container or network.
struct PublicCKServerTests {
    typealias Row = Database<PublicCKServer>.Row

    let json = Data(#"{"id":"42","title":"A"}"#.utf8)
    let id = PublicCKServer.Identifier(type: "Note", id: "42", zone: .default)

    @Test func namesRecordsByTypeAndIDAsJSON() {
        #expect(PublicCKServer.recordID(for: id).recordName == #"Note:"42""#)
        #expect(PublicCKServer.recordID(for: PublicCKServer.Identifier(type: "Note", id: 7, zone: .default)).recordName == "Note:7")
        #expect(PublicCKServer.recordID(for: PublicCKServer.Identifier(type: "Note", id: "a:b", zone: .default)).recordName == #"Note:"a:b""#)
    }

    @Test func aSaveIsANewRecordWithItsJSON() throws {
        let record = PublicCKServer.record(for: Row(id: id, json: json, tag: nil))
        #expect(record.recordType == "Note")
        #expect(record.recordID.recordName == #"Note:"42""#)
        #expect(record["json"] as? String == #"{"id":"42","title":"A"}"#)
        #expect((record["isDeleted"] as? NSNumber)?.boolValue == false)
        #expect(record.recordChangeTag == nil)
    }

    @Test func aRemovalSavesTheRecordMarkedDeleted() {
        let record = PublicCKServer.record(for: Row(id: id, json: nil, tag: nil))
        #expect(record["json"] == nil)
        #expect((record["isDeleted"] as? NSNumber)?.boolValue == true)
    }

    @Test func aTagRestoresTheRecordsSystemFields() throws {
        let original = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(for: id))
        original["json"] = "ignored"
        let restored = try #require(PublicCKServer.record(fromTag: PublicCKServer.tag(of: original)))
        #expect(restored.recordID == original.recordID)
        #expect(restored.recordType == "Note")
        #expect(restored["json"] == nil)
    }

    @Test func aSaveWithATagReusesItsRecord() {
        let original = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(for: id))
        let record = PublicCKServer.record(for: Row(id: id, json: json, tag: PublicCKServer.tag(of: original)))
        #expect(record.recordID == original.recordID)
        #expect(record.creationDate == original.creationDate)
    }

    @Test func aTagForAnotherRecordOrNotAnArchiveIsIgnored() {
        let other = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(for: PublicCKServer.Identifier(type: "Note", id: "7", zone: .default)))
        #expect(PublicCKServer.record(for: Row(id: id, json: json, tag: PublicCKServer.tag(of: other))).recordID.recordName == #"Note:"42""#)
        #expect(PublicCKServer.record(fromTag: Data([1, 2, 3])) == nil)
        #expect(PublicCKServer.record(for: Row(id: id, json: json, tag: Data([1, 2, 3]))).recordID.recordName == #"Note:"42""#)
    }

    @Test func aFetchedRecordBecomesARowWithItsTag() throws {
        let record = PublicCKServer.record(for: Row(id: id, json: json, tag: nil))
        let row = try #require(PublicCKServer.row(from: record))
        #expect(row.id == id)
        #expect(row.json == json)
        let tag = try #require(row.tag)
        #expect(PublicCKServer.record(fromTag: tag)?.recordID == record.recordID)
    }

    @Test func aRecordMarkedDeletedBecomesARemoval() throws {
        let record = PublicCKServer.record(for: Row(id: id, json: nil, tag: nil))
        #expect(PublicCKServer.row(from: record) == Row(id: id, json: nil, tag: nil))
    }

    @Test func aRecordNotNamedForItsTypeIsIgnored() {
        #expect(PublicCKServer.row(from: CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "42"))) == nil)
        #expect(PublicCKServer.row(from: CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: #"Post:"42""#))) == nil)
        #expect(PublicCKServer.row(from: CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "Note:not json"))) == nil)
    }
}
#endif
