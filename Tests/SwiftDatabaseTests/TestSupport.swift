import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server like `Local` whose values keep a tag, text such as `"01"`, as a syncing server's do, for tests of what the
/// database does with what a server sends.
struct Tagged: SyncableServer {
    typealias Zone = String
    typealias Tag = String
    static let defaultZone: String = "Default"
}

typealias TaggedDatabase = Database<Tagged>

extension Database where Server == Tagged {
    /// Opens a database in `file`, or in memory when `file` is `nil`, that registers `types` and keeps tags.
    convenience init(for types: [any Codable.Type], file: URL?) throws(Error) {
        try self.init(for: types, server: Tagged(), file: file)
    }
}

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

    /// The stored value, patch difference and tag for the value whose id is `key`, of any type: the tag as the text a
    /// `Tagged` server's tag holds.
    func row(_ key: String) throws -> (value: JSONRepresentation?, patch: String?, tag: String?) {
        let row = try #require(text(
            #"SELECT value, patch, CAST(tag AS TEXT) ->> '$' FROM "values" WHERE id ->> '$.id' = ?"#, [key]
        ).first)
        return (row[0].flatMap(JSONRepresentation.init(text:)), row[1], row[2])
    }

    /// Stores `local` as a value with unsynced changes from `synced`, or a local removal when `local` is `nil`.
    /// When the stored value whose id is `key` was last modified.
    func modified(_ key: String) throws -> Date? {
        try rows(where: "id ->> '$.id' = ?", [key]).first?.modified
    }

    func seed(synced: String, local: String?, type: String = "Note", modified: Date? = nil) throws {
        let base = try #require(JSONRepresentation(text: synced))
        let ours = try local.map { try #require(JSONRepresentation(text: $0)) }
        let patch = String(decoding: try JSONEncoder().encode(base.difference(from: ours ?? .null)), as: UTF8.self)
        try execute(
            #"INSERT OR REPLACE INTO "values" (id, value, patch, modified) VALUES (?, ?, ?, ?)"#,
            [Snapshot.ID(type: type, id: try #require(base["id"]), zone: Server.defaultZone).text, ours?.description, patch, modified?.timeIntervalSince1970]
        )
    }

    /// Every stored identifier, in order.
    func ids() throws -> [String?] {
        try text(#"SELECT id FROM "values" ORDER BY id"#).map { $0[0] }
    }
}

/// A row from the server for the value of `type` whose id is `key`.
func serverRow<Server: SyncableServer>(
    _ key: String, type: String = "Note", json: Data, tag: Server.Tag?, zone: Server.Zone = Server.defaultZone
) -> Database<Server>.Snapshot {
    Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: key, zone: zone), json: json, tag: tag)
}

/// A row from the server whose id is the JSON's `"id"`.
func server<Server: SyncableServer>(_ text: String, type: String = "Note", tag: Server.Tag?, modified: Date? = nil) -> Database<Server>.Snapshot {
    let id = JSONRepresentation(text: text)?["id"] ?? .null
    return Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: id, zone: Server.defaultZone), json: Data(text.utf8), tag: tag, modified: modified)
}

/// A removal from the server of the value of `type` whose id is `key`.
func removal<Server: SyncableServer>(_ key: String, type: String = "Note") -> Database<Server>.Snapshot {
    Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: key, zone: Server.defaultZone), json: nil, tag: nil)
}

extension DatabaseError {
    /// The SQLite result code of a `.table` error, or `nil` for any other case.
    var tableCode: Int32? { if case .table(let code, _) = self { code } else { nil } }
    /// The message of a `.schema` error, or `nil` for any other case.
    var schemaMessage: String? { if case .schema(let message) = self { message } else { nil } }
    /// The server's own error of a `.server` error, or `nil` for any other case.
    var serverError: (any Error)? { if case .server(let error) = self { error } else { nil } }
}
