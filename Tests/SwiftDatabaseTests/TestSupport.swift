import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A value whose id is plain text, so it lives in the default zone.
struct Note: Codable, Equatable, Identifiable {
    var id: String
    var title: String
}

extension Database {
    /// Merges each of `rows` from the server, as a session batch's `merge(snapshot:)` does, in one transaction.
    func save(server rows: [Snapshot]) throws(Error) {
        _ = try apply(rows.map { .merge($0) })
    }

    /// Returns once every committed transaction, including those its handlers commit, has been delivered.
    ///
    /// Calling it from a handler never returns.
    func waitForObservers() {
        while observers.withLock({ $0.waiting > 0 }) { delivery.sync {} }
    }

    /// The rows `sql` returns, with each column as text, or `nil` for `NULL` or a blob.
    func text(_ sql: String, _ arguments: [(any Sendable)?] = []) throws -> [[String?]] {
        try execute(sql, arguments).map { $0.map { $0 as? String } }
    }

    /// The stored value, patch difference and tag in hex for the value whose id is `key`, of any type.
    func row(_ key: String) throws -> (value: JSONRepresentation?, patch: String?, tag: String?) {
        let row = try #require(text(
            #"SELECT value, patch, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END FROM "values" WHERE id ->> '$.id' = ?"#, [key]
        ).first)
        return (row[0].flatMap(JSONRepresentation.init(text:)), row[1], row[2])
    }

    /// Stores `local` as a value with unsynced changes from `synced`, or a local removal when `local` is `nil`.
    func seed(synced: String, local: String?, type: String = "Note") throws {
        let base = try #require(JSONRepresentation(text: synced))
        let ours = try local.map { try #require(JSONRepresentation(text: $0)) }
        let patch = String(decoding: try JSONEncoder().encode(base.difference(from: ours ?? .null)), as: UTF8.self)
        try execute(
            #"INSERT OR REPLACE INTO "values" (id, value, patch) VALUES (?, ?, ?)"#,
            [LocalDatabase.Snapshot.ID(type: type, id: try #require(base["id"]), zone: nil).text, ours?.description, patch]
        )
    }

    /// Every stored identifier, in order.
    func ids() throws -> [String?] {
        try text(#"SELECT id FROM "values" ORDER BY id"#).map { $0[0] }
    }
}

/// A row from the server for the value of `type` whose id is `key`.
func serverRow<Server: SyncableServer>(_ key: String, type: String = "Note", json: Data, tag: Data?, zone: String? = nil) -> Database<Server>.Snapshot
where Server.Zone == String? {
    Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: key, zone: zone), json: json, tag: tag)
}

/// A row from the server whose id is the JSON's `"id"`.
func server<Server: SyncableServer>(_ text: String, type: String = "Note", tag: Data?) -> Database<Server>.Snapshot
where Server.Zone == String? {
    let id = JSONRepresentation(text: text)?["id"] ?? .null
    return Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: id, zone: nil), json: Data(text.utf8), tag: tag)
}

/// A removal from the server of the value of `type` whose id is `key`.
func removal<Server: SyncableServer>(_ key: String, type: String = "Note") -> Database<Server>.Snapshot
where Server.Zone == String? {
    Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: key, zone: nil), json: nil, tag: nil)
}

extension DatabaseError {
    /// The SQLite result code of a `.table` error, or `nil` for any other case.
    var tableCode: Int32? { if case .table(let code, _) = self { code } else { nil } }
    /// The message of a `.schema` error, or `nil` for any other case.
    var schemaMessage: String? { if case .schema(let message) = self { message } else { nil } }
    /// The message of a `.deleteDenied` error, or `nil` for any other case.
    var deleteDeniedMessage: String? { if case .deleteDenied(let message) = self { message } else { nil } }
    /// The server's own error of a `.server` error, or `nil` for any other case.
    var serverError: (any Error)? { if case .server(let error) = self { error } else { nil } }
}
