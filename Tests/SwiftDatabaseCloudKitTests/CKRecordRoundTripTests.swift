#if canImport(CloudKit)
import CloudKit
import Foundation
@testable import SwiftDatabase
@testable import SwiftDatabaseCloudKit
import Synchronization
import Testing

extension CKRecordEncoderTests.Item: Identifiable {}

/// A server that keeps records in memory, sent through `CKRecordEncoder` and fetched through `CKRecordDecoder`, so a
/// value travels through a `CKRecord` on its way between databases.
///
/// Like CloudKit, it saves only the fields a record changed onto the record it holds, and a value is confirmed as it
/// was sent, as `CKRecordServer` confirms it.
final class RecordCloud: SyncableServer {
    typealias Zone = String?
    typealias Token = Int

    /// Every record the cloud holds, by name.
    let records = Mutex<[String: CKRecord]>([:])
    /// The keys each record last sent, by name.
    let sentKeys = Mutex<[String: Set<String>]>([:])

    func fetchChanges(into session: Database<RecordCloud>.Session) async throws {
        let decoder = CKRecordDecoder(schemas: session.schemas)
        let rows: [Database<RecordCloud>.Row] = records.withLock { $0.values.compactMap { decoder.decode($0, in: nil) } }
        try session.transaction { batch in
            for row in rows { batch.merge(row: row) }
        }
    }

    func sendChanges(from session: Database<RecordCloud>.Session) async throws {
        let encoder = CKRecordEncoder(schemas: session.schemas)
        var accepted: [Database<RecordCloud>.Row] = []
        for row in try session.pending() where row.json != nil {
            let sent = encoder.encode(row: row)
            sentKeys.withLock { $0[sent.recordID.recordName] = Set(sent.changedKeys()) }
            let tag = records.withLock { records in
                guard let saved = records[sent.recordID.recordName] else {
                    records[sent.recordID.recordName] = sent
                    return sent.systemFields
                }
                for key in sent.changedKeys() { saved[key] = sent[key] }
                return saved.systemFields
            }
            accepted.append(Database<RecordCloud>.Row(id: row.id, json: row.json, tag: tag))
        }
        try session.transaction { batch in
            for row in accepted { batch.rebase(row: row) }
        }
    }
}

/// A value's stored text after it travels through a `CKRecord`, on the device that sent it and on another.
struct CKRecordRoundTripTests {
    let item = CKRecordEncoderTests().item

    /// The stored `value` and `revert` of the only row in `database`.
    func stored(_ database: Database<RecordCloud>) throws -> (value: String?, revert: String?) {
        let row = try #require(database.execute(#"SELECT value, revert FROM "values""#).first)
        return (row[0], row[1])
    }

    @Test func theSendingDeviceKeepsItsValueAndIsInSync() async throws {
        let database = try Database(for: [CKRecordEncoderTests.Item.self], server: RecordCloud(), file: nil)
        try database.transaction { $0.insert(item) }
        let before = try stored(database)
        #expect(before.revert != nil, "Saved and not yet synced.")

        let changes = Mutex(0)
        let observer = database.observe { _ in changes.withLock { $0 += 1 } }
        try await database.sync()
        database.waitForObservers()
        withExtendedLifetime(observer) {}

        let after = try stored(database)
        #expect(after.value == before.value, "The stored text is unchanged, byte for byte.")
        #expect(after.revert == nil, "Nothing is left to send.")
        #expect(changes.withLock { $0 } == 0, "Confirming the value as sent changes nothing the app can see.")
        #expect(try database.fetch(CKRecordEncoderTests.Item.self, id: "42") == item)

        try await database.sync()
        #expect(try stored(database) == after, "Fetching its own record back, read by the decoder, changes nothing.")
    }

    @Test func anotherDeviceStoresTheSameText() async throws {
        let cloud = RecordCloud()
        let sender = try Database(for: [CKRecordEncoderTests.Item.self], server: cloud, file: nil)
        try sender.transaction { $0.insert(item) }
        try await sender.sync()

        let receiver = try Database(for: [CKRecordEncoderTests.Item.self], server: cloud, file: nil)
        try await receiver.sync()
        #expect(try stored(receiver).value == stored(sender).value, "Both devices store the same text, byte for byte.")
        #expect(try stored(receiver).revert == nil)
        #expect(try receiver.fetch(CKRecordEncoderTests.Item.self, id: "42") == item)
    }

    @Test func anEditSendsOnlyItsKeysAndStaysInSync() async throws {
        let cloud = RecordCloud()
        let database = try Database(for: [CKRecordEncoderTests.Item.self], server: cloud, file: nil)
        try database.transaction { $0.insert(item) }
        try await database.sync()

        var edited = item
        edited.title = "B"
        try database.transaction { $0.insert(edited) }
        try await database.sync()
        #expect(cloud.sentKeys.withLock { $0[#"Item:"42""#] } == ["title"], "Only the edited key is sent.")
        #expect(try stored(database).revert == nil)
        #expect(try database.fetch(CKRecordEncoderTests.Item.self, id: "42") == edited)

        let receiver = try Database(for: [CKRecordEncoderTests.Item.self], server: cloud, file: nil)
        try await receiver.sync()
        #expect(try stored(receiver).value == stored(database).value, "The edited record reads back whole on another device.")
    }
}
#endif
