#if canImport(CloudKit)
public import CloudKit
public import Foundation
public import SwiftDatabase
import Versioning

/// Syncs a `Database` with a CloudKit container's public database.
///
/// Each value is one record: its record type is the value's type name, its record name is `<type>:<id as JSON>`,
/// and its `json` field holds the value as JSON text. The public database never reports deletions, so a removal is
/// saved as the record with `isDeleted` set to `1`, and fetched back as a removal.
///
/// The public database has a single zone, so its identifier has none.
///
/// In the CloudKit Dashboard, mark `modificationDate` queryable and sortable for every record type, or fetching fails.
public struct PublicCKServer: SyncableServer {
    public typealias Identifier = RecordID<DefaultZone>
    /// The server's latest `modificationDate` the database has seen.
    public typealias Token = Date

    let database: CKDatabase

    /// A server for `container`'s public database.
    public init(container: CKContainer = .default()) {
        database = container.publicCloudDatabase
    }

    /// Fetches every record modified at or after `token`, one registered type after another, a page at a time.
    ///
    /// Pages keep the starting token, so a fetch that stops partway starts over from it, and only the last save
    /// moves the token to the newest `modificationDate` seen. Querying at or after it, rather than after it, never
    /// skips two records saved in the same instant. The overlap comes back as values already saved.
    public func fetchChanges(into session: Database<Self>.Session) async throws {
        let start = try session.token() ?? .distantPast
        var latest = start
        for recordType in session.schemas.keys.sorted() {
            let query = CKQuery(recordType: recordType, predicate: NSPredicate(format: "modificationDate >= %@", start as NSDate))
            query.sortDescriptors = [NSSortDescriptor(key: "modificationDate", ascending: true)]
            var results = try await database.records(matching: query, desiredKeys: Self.fields)
            while true {
                let records = results.matchResults.compactMap { try? $0.1.get() }
                latest = records.compactMap(\.modificationDate).reduce(latest) { Swift.max($0, $1) }
                try session.save(records.compactMap(Self.row(from:)), through: start)
                guard let cursor = results.queryCursor else { break }
                results = try await database.records(continuingMatchFrom: cursor, desiredKeys: Self.fields)
            }
        }
        try session.save([], through: latest)
    }

    /// Saves each pending row as a record, in batches of at most 400, each only if the server's record is unchanged
    /// since its tag.
    ///
    /// A record that changed on the server is left out, so the next fetch merges it. A batch CloudKit finds too large
    /// is split in half and sent again.
    public func sendChanges(from session: Database<Self>.Session) async throws {
        let records = try session.pending().map(Self.record(for:))
        var start = records.startIndex
        while start < records.endIndex {
            let end = min(start + Self.batchLimit, records.endIndex)
            try await upload(Array(records[start..<end]), to: session)
            start = end
        }
    }

    /// Saves `records`, and confirms each one CloudKit accepted.
    private func upload(_ records: [CKRecord], to session: Database<Self>.Session) async throws {
        let results: [CKRecord.ID: Result<CKRecord, any Error>]
        do {
            results = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false).saveResults
        } catch let error as CKError where error.code == .limitExceeded && records.count > 1 {
            let half = records.count / 2
            try await upload(Array(records[..<half]), to: session)
            try await upload(Array(records[half...]), to: session)
            return
        }
        try session.confirm(results.values.compactMap { try? $0.get() }.compactMap(Self.row(from:)))
    }
}

extension PublicCKServer {
    /// CloudKit's most records per request.
    static let batchLimit = 400
    /// The fields each record holds.
    static let fields: [CKRecord.FieldKey] = ["json", "isDeleted"]

    /// The record ID for `id`: `<type>:<id as JSON>`, since record names are unique across every record type.
    static func recordID(for id: Identifier) -> CKRecord.ID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(id.id)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        return CKRecord.ID(recordName: "\(id.type):\(json)")
    }

    /// The row `record` brings: a removal when it is marked deleted, otherwise its `json` with its system fields as
    /// the tag. A record not named `<type>:<id as JSON>` is not one of ours, so it brings nothing.
    static func row(from record: CKRecord) -> Database<Self>.Row? {
        let type = record.recordType, name = record.recordID.recordName
        guard name.hasPrefix(type + ":"),
              let id = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(name.dropFirst(type.count + 1).utf8))
        else { return nil }
        let identifier = Identifier(type: type, id: id, zone: .default)
        if (record["isDeleted"] as? NSNumber)?.boolValue == true {
            return Database<Self>.Row(id: identifier, json: nil, tag: nil)
        }
        let json = Data(((record["json"] as? String) ?? "").utf8)
        return Database<Self>.Row(id: identifier, json: json, tag: tag(of: record))
    }

    /// The record that saves `row`: the one its tag restores, so CloudKit can tell whether the server changed it
    /// since, or a new record when it has no tag.
    static func record(for row: Database<Self>.Row) -> CKRecord {
        let recordID = recordID(for: row.id)
        let restored = row.tag.flatMap(record(fromTag:)).flatMap { $0.recordID == recordID && $0.recordType == row.id.type ? $0 : nil }
        let record = restored ?? CKRecord(recordType: row.id.type, recordID: recordID)
        record["json"] = row.json.map { String(decoding: $0, as: UTF8.self) }
        record["isDeleted"] = Int64(row.json == nil ? 1 : 0)
        return record
    }

    /// `record`'s system fields, such as its change tag, archived as the tag.
    static func tag(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    /// The record whose system fields `tag` archives, with no fields of its own, or `nil` when it is not one.
    static func record(fromTag tag: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: tag) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }
}
#endif
