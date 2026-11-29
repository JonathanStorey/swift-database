#if canImport(CloudKit)
import CloudKit
import Foundation
import SwiftDatabase
@testable import SwiftDatabaseCloudKit
import Testing

/// The record mapping, which runs without a CloudKit container or network.
struct PublicCKServerTests {
    let json = Data(#"{"id":"42","title":"A"}"#.utf8)

    @Test func namesRecordsByTypeAndKey() {
        #expect(PublicCKServer.recordID(type: "Note", key: "42").recordName == "Note:42")
        #expect(PublicCKServer.recordID(type: "Note", key: "a:b").recordName == "Note:a:b")
    }

    @Test func anInsertionSavesItsJSONAsANewRecord() throws {
        let record = PublicCKServer.record(for: .insert(type: "Note", key: "42", store: .default, json: json, tag: nil))
        #expect(record.recordType == "Note")
        #expect(record.recordID.recordName == "Note:42")
        #expect(record["json"] as? String == #"{"id":"42","title":"A"}"#)
        #expect((record["isDeleted"] as? NSNumber)?.boolValue == false)
        #expect(record.recordChangeTag == nil)
    }

    @Test func aRemovalSavesTheRecordMarkedDeleted() {
        let record = PublicCKServer.record(for: .remove(type: "Note", key: "42", store: .default))
        #expect(record.recordID.recordName == "Note:42")
        #expect(record["json"] == nil)
        #expect((record["isDeleted"] as? NSNumber)?.boolValue == true)
    }

    @Test func aTagRestoresTheRecordsSystemFields() throws {
        let original = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(type: "Note", key: "42"))
        original["json"] = "ignored"
        let restored = try #require(PublicCKServer.record(fromTag: PublicCKServer.tag(of: original)))
        #expect(restored.recordID == original.recordID)
        #expect(restored.recordType == "Note")
        // Only system fields are archived.
        #expect(restored["json"] == nil)
    }

    @Test func aSaveWithATagReusesItsRecord() {
        let original = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(type: "Note", key: "42"))
        let tag = PublicCKServer.tag(of: original)
        let record = PublicCKServer.record(for: .insert(type: "Note", key: "42", store: .default, json: json, tag: tag))
        #expect(record.recordID == original.recordID)
        #expect(record.creationDate == original.creationDate)
        #expect(record["json"] as? String == #"{"id":"42","title":"A"}"#)
    }

    @Test func aTagForAnotherRecordIsIgnored() {
        let other = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(type: "Note", key: "7"))
        let record = PublicCKServer.record(for: .insert(type: "Note", key: "42", store: .default, json: json, tag: PublicCKServer.tag(of: other)))
        #expect(record.recordID.recordName == "Note:42")
    }

    @Test func aTagThatIsNotAnArchiveIsIgnored() {
        #expect(PublicCKServer.record(fromTag: Data([1, 2, 3])) == nil)
        let record = PublicCKServer.record(for: .insert(type: "Note", key: "42", store: .default, json: json, tag: Data([1, 2, 3])))
        #expect(record.recordID.recordName == "Note:42")
    }

    @Test func aFetchedRecordBecomesAnInsertionWithItsTag() throws {
        let record = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(type: "Note", key: "42"))
        record["json"] = #"{"id":"42","title":"A"}"#
        record["isDeleted"] = Int64(0)
        let change = try #require(PublicCKServer.change(from: record))
        guard case .insert(let row) = change else { Issue.record("Expected an insertion"); return }
        #expect(row.id.type == "Note")
        #expect(row.id.key == "42")
        #expect(row.id.store == .default)
        #expect(row.json == json)
        let tag = try #require(row.tag)
        #expect(PublicCKServer.record(fromTag: tag)?.recordID == record.recordID)
    }

    @Test func aRecordMarkedDeletedBecomesARemoval() throws {
        let record = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(type: "Note", key: "42"))
        record["isDeleted"] = Int64(1)
        #expect(PublicCKServer.change(from: record) == .remove(type: "Note", key: "42", store: .default))
    }

    @Test func aRecordWithoutJSONBecomesAnEmptyBody() throws {
        let record = CKRecord(recordType: "Note", recordID: PublicCKServer.recordID(type: "Note", key: "42"))
        guard case .insert(let row) = try #require(PublicCKServer.change(from: record)) else {
            Issue.record("Expected an insertion")
            return
        }
        // The database keeps only its tag, as for any body that is not a JSON object.
        #expect(row.json == Data())
    }

    @Test func aRecordNotNamedForItsTypeIsIgnored() {
        let record = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "42"))
        #expect(PublicCKServer.change(from: record) == nil)
        let other = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "Post:42"))
        #expect(PublicCKServer.change(from: other) == nil)
    }

    @Test func keysWithColonsSurviveTheRoundTrip() throws {
        let record = PublicCKServer.record(for: .insert(type: "Note", key: "a:b", store: .default, json: json, tag: nil))
        guard case .insert(let row) = try #require(PublicCKServer.change(from: record)) else {
            Issue.record("Expected an insertion")
            return
        }
        #expect(row.id.key == "a:b")
    }
}
#endif
