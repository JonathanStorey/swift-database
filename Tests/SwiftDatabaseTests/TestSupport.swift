import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server like `Local` whose values keep a tag, text such as `"01"`, as a syncing server's do, for tests of what the
/// database does with what a server sends.
struct Tagged: SyncableServer {
    typealias Tag = String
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

    /// The stored value, base and tag for the value whose id is `key`, of any type: the tag as the text a
    /// `Tagged` server's tag holds.
    func row(_ key: String) throws -> (value: JSONRepresentation?, base: String?, tag: String?) {
        let row = try #require(text(
            #"SELECT value, base, CAST(tag AS TEXT) ->> '$' FROM snapshots WHERE CAST(id ->> '$' AS TEXT) = ?"#, [key]
        ).first)
        return (row[0].flatMap(JSONRepresentation.init(text:)), row[1], row[2])
    }

    /// Stores `local` as a value with unsynced changes from `synced`, or a local removal when `local` is `nil`.
    /// When the stored value whose id is `key` was last modified.
    func modified(_ key: String) throws -> Date? {
        try rows(where: "CAST(id ->> '$' AS TEXT) = ?", [key]).first?.modified
    }

    func seed(synced: String, local: String?, type: String = "Note", modified: Date? = nil) throws {
        let base = try #require(JSONRepresentation(text: synced))
        let ours = try local.map { try #require(JSONRepresentation(text: $0)) }
        let id: JSONRepresentation = try #require(base["id"])
        try execute(
            #"INSERT OR REPLACE INTO "values" (zone, owner, type, id, value, base, modified) VALUES ('Default', '', ?, ?, ?, ?, ?)"#,
            [type, id.text, ours?.description, base.description, modified?.timeIntervalSince1970]
        )
    }

    /// Every stored identifier, in order.
    func ids() throws -> [String?] {
        try text(#"SELECT json_object('id', json(id), 'type', type, 'zone', zone) FROM snapshots ORDER BY 1"#).map { $0[0] }
    }
}

/// A row from the server for the value of `type` whose id is `key`.
func serverRow<Server: SyncableServer>(
    _ key: String, type: String = "Note", json: Data, tag: Server.Tag?, zone: Zone = Zone.default
) -> Database<Server>.Snapshot {
    Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: key, zone: zone), json: json, tag: tag)
}

/// A row from the server whose id is the JSON's `"id"`.
func server<Server: SyncableServer>(_ text: String, type: String = "Note", tag: Server.Tag?, modified: Date? = nil) -> Database<Server>.Snapshot {
    let id = JSONRepresentation(text: text)?["id"] ?? .null
    return Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: id, zone: Zone.default), json: Data(text.utf8), tag: tag, modified: modified)
}

/// A removal from the server of the value of `type` whose id is `key`.
func removal<Server: SyncableServer>(_ key: String, type: String = "Note") -> Database<Server>.Snapshot {
    Database<Server>.Snapshot(id: Database<Server>.Snapshot.ID(type: type, id: key, zone: Zone.default), json: nil, tag: nil)
}

extension DatabaseError {
    /// The SQLite result code of a `.table` error, or `nil` for any other case.
    var tableCode: Int32? { if case .table(let code, _) = self { code } else { nil } }
    /// The message of a `.schema` error, or `nil` for any other case.
    var schemaMessage: String? { if case .schema(let message) = self { message } else { nil } }
    /// The server's own error of a `.server` error, or `nil` for any other case.
    var serverError: (any Error)? { if case .server(let error) = self { error } else { nil } }
}

// Reads a relationship by its source's id alone, so a test can check what was saved without building the source. The
// app reads through the property itself, as `context.fetch(note.tags)`.
extension KeyPath where Root: Decodable {
    /// The address of the property this key path reads in the value of `Root` with `id` in `zone`.
    func address(of id: some Encodable, in zone: Zone) throws(DatabaseError) -> Relationship.Address {
        guard let end = relationshipEnd() else { throw .schema("\(self) names no @References or @Reference property.") }
        return Relationship.Address(source: Relationship.Reference.Path(type: end.type, path: end.path, id: JSONRepresentation(identifier: id)), zone: zone)
    }
}

extension Database {
    func fetch<Source: Decodable & Identifiable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Source, [T]>, of sourceID: Source.ID, in zone: Zone = .default
    ) throws(DatabaseError) -> [T] where Source.ID: Encodable, T.ID: Codable & Sendable {
        try fetch(T.self, at: try keyPath.address(of: sourceID, in: zone))
    }

    func fetch<Source: Decodable & Identifiable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Source, T?>, of sourceID: Source.ID, in zone: Zone = .default
    ) throws(DatabaseError) -> T? where Source.ID: Encodable, T.ID: Codable & Sendable {
        try fetch(T.self, at: try keyPath.address(of: sourceID, in: zone)).first
    }
}

extension Database.Context {
    func fetch<Source: Decodable & Identifiable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Source, [T]>, of sourceID: Source.ID, in zone: Zone = .default
    ) throws(DatabaseError) -> [T] where Source.ID: Encodable, T.ID: Codable & Sendable {
        observing(try read(try keyPath.address(of: sourceID, in: zone), of: T.self))
    }

    func fetch<Source: Decodable & Identifiable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Source, T?>, of sourceID: Source.ID, in zone: Zone = .default
    ) throws(DatabaseError) -> T? where Source.ID: Encodable, T.ID: Codable & Sendable {
        observing(try read(try keyPath.address(of: sourceID, in: zone), of: T.self)).first
    }
}
