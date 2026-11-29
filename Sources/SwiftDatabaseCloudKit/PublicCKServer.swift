#if canImport(CloudKit)
public import CloudKit
public import Foundation
public import SwiftDatabase

/// Syncs a `Database` with a CloudKit container's public database.
///
/// Each value is one record: its record type is the value's type name, its record name is `<type>:<key>`, and its
/// `json` field holds the value as JSON text. The public database never reports deletions, so a removal is saved as
/// the record with `isDeleted` set to `1`, and fetched back as a removal.
///
/// The public database has a single zone, so only `Database.Storage.default` syncs. Other stores stay local.
///
/// In the CloudKit Dashboard, mark `modificationDate` queryable and sortable for every record type, or fetching fails.
public struct PublicCKServer: SyncableServer {
    /// The server's latest `modificationDate` the database has seen.
    public typealias Token = Date

    let database: CKDatabase
    /// The record type of each registered type, queried one after another.
    let recordTypes: [String]

    /// A server for `types` in `container`'s public database.
    public init(for types: [any Codable.Type], container: CKContainer = .default()) {
        self.init(database: container.publicCloudDatabase, recordTypes: types.map { String(describing: $0) })
    }

    /// A server for `types` in `container`'s public database.
    public init(for types: any Codable.Type..., container: CKContainer = .default()) {
        self.init(for: types, container: container)
    }

    init(database: CKDatabase, recordTypes: [String]) {
        self.database = database
        self.recordTypes = recordTypes
    }

    /// Fetches every record modified at or after `token`, one record type after another, a page at a time.
    ///
    /// Pages keep the starting token, so a fetch that stops partway starts over from it, and only the last call
    /// moves the token to the newest `modificationDate` seen. Querying at or after it, rather than after it, never
    /// skips two records saved in the same instant. The overlap comes back as values already saved.
    public func fetch(since token: Date?, in storage: Database.Storage, batch: @Sendable ([Database.Change], Date) throws -> Void) async throws {
        guard storage == .default else { return }
        let start = token ?? .distantPast
        var latest = start
        for recordType in recordTypes {
            let query = CKQuery(recordType: recordType, predicate: NSPredicate(format: "modificationDate >= %@", start as NSDate))
            query.sortDescriptors = [NSSortDescriptor(key: "modificationDate", ascending: true)]
            var page = try await database.records(matching: query, desiredKeys: Self.fields)
            while true {
                let records = page.matchResults.compactMap { try? $0.1.get() }
                latest = records.compactMap(\.modificationDate).reduce(latest) { Swift.max($0, $1) }
                try batch(records.compactMap(Self.change(from:)), start)
                guard let cursor = page.queryCursor else { break }
                page = try await database.records(continuingMatchFrom: cursor, desiredKeys: Self.fields)
            }
        }
        try batch([], latest)
    }

    /// Saves `changes` in batches of at most 400 records, each only if the server's record is unchanged since its tag.
    ///
    /// A record that changed on the server is left out, so the next fetch merges it. A batch CloudKit finds too large
    /// is split in half and sent again.
    public func send(_ changes: [Database.Change], in storage: Database.Storage, batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        guard storage == .default else { return }
        var start = changes.startIndex
        while start < changes.endIndex {
            let end = min(start + Self.batchLimit, changes.endIndex)
            try await upload(Array(changes[start..<end]), batch: batch)
            start = end
        }
    }

    private func upload(_ changes: [Database.Change], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        var ids: [CKRecord.ID: Database.Row.ID] = [:]
        let records = changes.map { change in
            let record = Self.record(for: change)
            ids[record.recordID] = change.row.id
            return record
        }
        let results: [CKRecord.ID: Result<CKRecord, any Error>]
        do {
            results = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false).saveResults
        } catch let error as CKError where error.code == .limitExceeded && changes.count > 1 {
            let half = changes.count / 2
            try await upload(Array(changes[..<half]), batch: batch)
            try await upload(Array(changes[half...]), batch: batch)
            return
        }
        var accepted: [Database.Row.ID: Data?] = [:]
        for (recordID, result) in results {
            guard let id = ids[recordID], case .success(let record) = result else { continue }
            accepted.updateValue(Self.tag(of: record), forKey: id)
        }
        try batch(accepted)
    }
}

extension PublicCKServer {
    /// CloudKit's most records per request.
    static let batchLimit = 400
    /// The fields each record holds.
    static let fields: [CKRecord.FieldKey] = ["json", "isDeleted"]

    /// The record name for the value with `key` of `type`: `<type>:<key>`, since record names are unique across
    /// every record type.
    static func recordID(type: String, key: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "\(type):\(key)")
    }

    /// The change `record` brings: a removal when it is marked deleted, otherwise an insertion of its `json` with
    /// its system fields as the tag. A record not named `<type>:<key>` is not one of ours, so it brings nothing.
    static func change(from record: CKRecord) -> Database.Change? {
        let type = record.recordType, name = record.recordID.recordName
        guard name.hasPrefix(type + ":") else { return nil }
        let key = String(name.dropFirst(type.count + 1))
        if (record["isDeleted"] as? NSNumber)?.boolValue == true {
            return .remove(type: type, key: key, store: .default)
        }
        let json = Data(((record["json"] as? String) ?? "").utf8)
        return .insert(type: type, key: key, store: .default, json: json, tag: tag(of: record))
    }

    /// The record that saves `change`: the one its tag restores, so CloudKit can tell whether the server changed it
    /// since, or a new record when it has no tag.
    static func record(for change: Database.Change) -> CKRecord {
        let row = change.row
        let recordID = recordID(type: row.id.type, key: row.id.key)
        let restored = row.tag.flatMap(record(fromTag:)).flatMap { $0.recordID == recordID && $0.recordType == row.id.type ? $0 : nil }
        let record = restored ?? CKRecord(recordType: row.id.type, recordID: recordID)
        switch change {
        case .insert(let row):
            record["json"] = row.json.map { String(decoding: $0, as: UTF8.self) }
            record["isDeleted"] = Int64(0)
        case .remove:
            record["json"] = nil
            record["isDeleted"] = Int64(1)
        }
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

private extension Database.Change {
    var row: Database.Row {
        switch self {
        case .insert(let row), .remove(let row): row
        }
    }
}
#endif
