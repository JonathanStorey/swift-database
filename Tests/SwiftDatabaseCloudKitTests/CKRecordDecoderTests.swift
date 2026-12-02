#if canImport(CloudKit)
import CloudKit
import Foundation
@testable import SwiftDatabase
@testable import SwiftDatabaseCloudKit
import Testing
import Versioning

/// The decoder's record mapping, read back from what the encoder writes.
struct CKRecordDecoderTests {
    typealias Row = LocalDatabase.Row
    typealias Item = CKRecordEncoderTests.Item

    let item = CKRecordEncoderTests().item
    let id = Row.ID(type: "Item", id: "42", zone: nil)

    func schemas() throws -> [String: JSONSchema] {
        ["Item": try JSONSchema(for: Item.self)]
    }

    /// The JSON of `row`, read as a representation.
    func value(_ row: Row?) throws -> JSONRepresentation {
        try JSONDecoder().decode(JSONRepresentation.self, from: try #require(row?.json))
    }

    @Test(arguments: [
        (CKRecordEncoder.DateEncodingStrategy.deferredToDate, CKRecordEncoder.DecimalEncodingStrategy.string),
        (.timestamp, .double),
    ])
    func readsBackWhatTheEncoderWrote(dates: CKRecordEncoder.DateEncodingStrategy, decimals: CKRecordEncoder.DecimalEncodingStrategy) throws {
        var encoder = CKRecordEncoder(schemas: try schemas())
        (encoder.dateEncodingStrategy, encoder.decimalEncodingStrategy) = (dates, decimals)
        let record = encoder.encode(row: Row(id: id, json: try JSONEncoder().encode(item), tag: nil))
        let row: Row? = CKRecordDecoder(schemas: try schemas()).decode(record, in: nil)
        #expect(row?.id == id)
        let decoded = try value(row)
        #expect(decoded.difference(from: try JSONRepresentation(item)).isEmpty, "\(decoded)")
        #expect(try JSONDecoder().decode(Item.self, from: try #require(row?.json)) == item, "The value comes back equal to the one encoded.")
    }

    @Test func theTagRestoresTheRecord() throws {
        let record = CKRecordEncoder(schemas: try schemas()).encode(row: Row(id: id, json: try JSONEncoder().encode(item), tag: nil))
        let row: Row? = CKRecordDecoder(schemas: try schemas()).decode(record, in: nil)
        let tag = try #require(row?.tag)
        #expect(CKRecord(systemFields: tag)?.recordID == record.recordID)
    }

    @Test func fieldsWithoutASchemaReadInTheirNaturalForm() throws {
        let record = CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: #"Item:"42""#))
        record["count"] = NSNumber(value: Int64(1))
        record["ratio"] = NSNumber(value: 0.25)
        record["title"] = "A" as NSString
        record["photo"] = Data([0, 1, 254, 255]) as NSData
        record["seen"] = NSDate(timeIntervalSinceReferenceDate: 100.5)
        record["tags"] = ["x", "y"] as NSArray
        record["asset"] = CKRecord.Reference(recordID: CKRecord.ID(recordName: "other"), action: .none)
        let row: Row? = CKRecordDecoder(schemas: [:]).decode(record, in: nil)
        #expect(try value(row) == [
            "count": 1, "ratio": 0.25, "title": "A", "photo": "AAH+/w==", "seen": 100.5, "tags": ["x", "y"],
        ])
    }

    @Test func aFieldWinsOverItsJSONEntry() throws {
        let record = CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: #"Item:"42""#))
        record["title"] = "field" as NSString
        record["json"] = #"{"title":"json","inner":{"a":1}}"# as NSString
        let row: Row? = CKRecordDecoder(schemas: try schemas()).decode(record, in: nil)
        #expect(try value(row) == ["title": "field", "inner": ["a": 1]])
    }

    @Test func aDecimalStringIsReadAsItsExactNumber() throws {
        let record = CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: #"Item:"42""#))
        record["price"] = "3.1415926535897932384626433832795028841" as NSString
        record["title"] = "3.5" as NSString
        let row: Row? = CKRecordDecoder(schemas: try schemas()).decode(record, in: nil)
        let text = String(decoding: try #require(row?.json), as: UTF8.self)
        #expect(text == #"{"price":3.1415926535897932384626433832795028841,"title":"3.5"}"#)

        record["price"] = "not a number" as NSString
        let invalid: Row? = CKRecordDecoder(schemas: try schemas()).decode(record, in: nil)
        #expect(try value(invalid)["price"] == "not a number", "Text that is not a number is read as it is.")
    }

    @Test func aRecordNotNamedForItsTypeIsIgnored() throws {
        let decoder = CKRecordDecoder(schemas: try schemas())
        let share: Row? = decoder.decode(CKRecord(recordType: "cloudkit.share", recordID: CKRecord.ID(recordName: "share")), in: nil)
        #expect(share == nil)
        let other: Row? = decoder.decode(CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: #"Note:"42""#)), in: nil)
        #expect(other == nil)
    }

    @Test func theServerNamesTheZone() throws {
        let record = CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: #"Item:"42""#))
        let row: Row? = CKRecordDecoder(schemas: try schemas()).decode(record, in: "work")
        #expect(row?.id.zone == "work")
        let shared: Database<PublicCKServer>.Row? = CKRecordDecoder(schemas: try schemas()).decode(record)
        #expect(shared?.id == Database<PublicCKServer>.Row.ID(type: "Item", id: "42", zone: .default))
    }
}
#endif
