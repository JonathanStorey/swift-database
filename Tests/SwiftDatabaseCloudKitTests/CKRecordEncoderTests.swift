#if canImport(CloudKit)
import CloudKit
import Foundation
@testable import SwiftDatabase
@testable import SwiftDatabaseCloudKit
import Testing
import Versioning

/// The encoder's record mapping, which runs without a CloudKit container or network.
struct CKRecordEncoderTests {
    typealias Row = LocalDatabase.Row

    struct Inner: Codable, Equatable { var a: Int }

    struct Item: Codable, Equatable {
        var id: String
        var title: String
        var count: Int
        var ratio: Double
        var isOn: Bool
        var created: Date
        var price: Decimal
        var photo: Data
        var link: URL
        var tags: [String]
        var scores: Set<Int>
        var note: String?
        var inner: Inner
    }

    let item = Item(
        id: "42", title: "A", count: 3, ratio: 0.5, isOn: true, created: Date(timeIntervalSinceReferenceDate: 812_345_678.25),
        price: Decimal(string: "0.1")!, photo: Data([0, 1, 254, 255]), link: URL(string: "https://example.com/a")!,
        tags: ["x", "y"], scores: [7], note: "n", inner: Inner(a: 1)
    )
    let id = Row.ID(type: "Item", id: "42", zone: nil)

    func encoder() throws -> CKRecordEncoder {
        CKRecordEncoder(schemas: ["Item": try JSONSchema(for: Item.self)])
    }

    /// A row of `value` with the system fields of a record the server already has, and the revert back to `base`.
    func row(_ value: Item, syncedAs base: Item?) throws -> Row {
        let server = CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: id.recordName))
        var row = Row(id: id, json: try JSONEncoder().encode(value), tag: server.systemFields)
        let synced = try base.map { try JSONRepresentation($0) } ?? .null
        row.revert = synced.difference(from: try JSONRepresentation(value))
        return row
    }

    @Test func namesRecordsByTypeAndIDAsJSON() throws {
        let record = try encoder().encode(row: Row(id: id, json: try JSONEncoder().encode(item), tag: nil))
        #expect(record.recordType == "Item")
        #expect(record.recordID.recordName == #"Item:"42""#)
        #expect(record.recordID.zoneID == CKRecordZone.default().zoneID)
        #expect(id.recordName == PublicCKServer.recordID(for: Database<PublicCKServer>.Row.ID(type: "Item", id: "42", zone: .default)).recordName)
    }

    @Test func declaredKeysBecomeFieldsOfTheirNearestType() throws {
        let record = try encoder().encode(row: Row(id: id, json: try JSONEncoder().encode(item), tag: nil))
        #expect(record["id"] as? String == "42")
        #expect(record["title"] as? String == "A")
        #expect(record["count"] as? Int64 == 3)
        #expect(record["ratio"] as? Double == 0.5)
        #expect(record["isOn"] as? Int64 == 1)
        #expect(record["created"] as? Double == 812_345_678.25, "Seconds since 2001, as JSONEncoder writes it.")
        #expect(record["price"] as? String == "0.1", "A Decimal keeps its exact text.")
        #expect(record["photo"] as? Data == Data([0, 1, 254, 255]))
        #expect(record["link"] as? String == "https://example.com/a")
        #expect(record["tags"] as? [String] == ["x", "y"])
        #expect(record["scores"] as? [Int64] == [7])
        #expect(record["note"] as? String == "n")
        #expect(record["json"] as? String == #"{"inner":{"a":1}}"#, "A nested object has no field type.")
    }

    @Test func timestampWritesADateField() throws {
        var encoder = try encoder()
        encoder.dateEncodingStrategy = .timestamp
        let record = encoder.encode(row: Row(id: id, json: try JSONEncoder().encode(item), tag: nil))
        #expect(record["created"] as? Date == Date(timeIntervalSinceReferenceDate: 812_345_678.25))
    }

    @Test func doubleWritesADecimalAsADouble() throws {
        var encoder = try encoder()
        encoder.decimalEncodingStrategy = .double
        let record = encoder.encode(row: Row(id: id, json: try JSONEncoder().encode(item), tag: nil))
        #expect(record["price"] as? Double == 0.1)
    }

    @Test func keysWithoutAFieldGoInJSON() throws {
        let json = Data(#"{"id":"42","title":"A","extra":true,"_hidden":1,"recordName":"x","json":"y"}"#.utf8)
        let record = try encoder().encode(row: Row(id: id, json: json, tag: nil))
        #expect(record["extra"] == nil)
        #expect(record["title"] as? String == "A")
        #expect(record["json"] as? String == #"{"_hidden":1,"extra":true,"json":"y","recordName":"x"}"#)

        let unregistered = CKRecordEncoder(schemas: [:]).encode(row: Row(id: id, json: json, tag: nil))
        #expect(unregistered["title"] == nil)
        #expect(unregistered["json"] as? String == #"{"_hidden":1,"extra":true,"id":"42","json":"y","recordName":"x","title":"A"}"#)
    }

    @Test func anIntegerBeyondInt64GoesInJSON() throws {
        struct Big: Codable { var id: String; var size: UInt64 }
        let encoder = CKRecordEncoder(schemas: ["Big": try JSONSchema(for: Big.self)])
        let big = Database<Local>.Row.ID(type: "Big", id: "1", zone: nil)
        let record = encoder.encode(row: Row(id: big, json: try JSONEncoder().encode(Big(id: "1", size: .max)), tag: nil))
        #expect(record["size"] == nil)
        #expect(record["json"] as? String == #"{"size":18446744073709551615}"#)
    }

    @Test func aSyncedRowSetsOnlyTheKeysItChanged() throws {
        var changed = item
        changed.title = "B"
        changed.tags.append("z")
        let record = try encoder().encode(row: row(changed, syncedAs: item))
        #expect(Set(record.changedKeys()) == ["title", "tags"])
        #expect(record["title"] as? String == "B")
        #expect(record["tags"] as? [String] == ["x", "y", "z"], "A list is sent whole.")
    }

    @Test func aKeyThatIsGoneIsSetToNil() throws {
        var changed = item
        changed.note = nil
        let record = try encoder().encode(row: row(changed, syncedAs: item))
        #expect(record.changedKeys().contains("note"))
        #expect(record["note"] == nil)
    }

    @Test func aNestedChangeRewritesJSON() throws {
        var changed = item
        changed.inner.a = 2
        let record = try encoder().encode(row: row(changed, syncedAs: item))
        #expect(Set(record.changedKeys()) == ["json"])
        #expect(record["json"] as? String == #"{"inner":{"a":2}}"#)
    }

    @Test func aValueNeverSyncedOrWithoutARevertSetsEveryKey() throws {
        let new = try encoder().encode(row: row(item, syncedAs: nil))
        #expect(new.changedKeys().count == 13)
        let tagged = Row(id: id, json: try JSONEncoder().encode(item), tag: try row(item, syncedAs: nil).tag)
        #expect(try encoder().encode(row: tagged).changedKeys().count == 13)
    }

    @Test func aRemovalSetsNoFields() throws {
        let record = try encoder().encode(row: Row(id: id, json: nil, tag: nil))
        #expect(record.changedKeys().isEmpty)
    }

    @Test func aZoneNamesTheRecordsZone() throws {
        let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)
        let record = try encoder().encode(row: Row(id: id, json: try JSONEncoder().encode(item), tag: nil), in: zone)
        #expect(record.recordID.zoneID == zone)
    }
}
#endif
