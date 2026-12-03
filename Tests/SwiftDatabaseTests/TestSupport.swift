import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A value whose id is plain text, so it lives in the default zone.
struct Note: Codable, Equatable, Identifiable {
    var id: String
    var title: String
}

extension Database {
    /// The stored value, revert difference and tag in hex for the value whose id is `key`, of any type.
    func row(_ key: String) throws -> (value: JSONRepresentation?, revert: String?, tag: String?) {
        let row = try #require(execute(
            #"SELECT value, revert, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END FROM "values" WHERE id ->> '$.id' = ?"#, [key]
        ).first)
        return (row[0].flatMap(JSONRepresentation.init(text:)), row[1], row[2])
    }

    /// Stores `local` as a value with unsynced changes from `synced`, or a local removal when `local` is `nil`.
    func seed(synced: String, local: String?, type: String = "Note") throws {
        let base = try #require(JSONRepresentation(text: synced))
        let ours = try local.map { try #require(JSONRepresentation(text: $0)) }
        let revert = String(decoding: try JSONEncoder().encode(base.difference(from: ours ?? .null)), as: UTF8.self)
        try execute(
            #"INSERT OR REPLACE INTO "values" (id, value, revert) VALUES (?, ?, ?)"#,
            [LocalDatabase.Row.ID(type: type, id: try #require(base["id"]), zone: nil).text, ours?.description, revert]
        )
    }

    /// Every stored identifier, in order.
    func ids() throws -> [String?] {
        try execute(#"SELECT id FROM "values" ORDER BY id"#).map { $0[0] }
    }
}

/// A row from the server for the value of `type` whose id is `key`.
func serverRow<Server: SyncableServer>(_ key: String, type: String = "Note", json: Data, tag: Data?, zone: String? = nil) -> Database<Server>.Row
where Server.Zone == String? {
    Database<Server>.Row(id: Database<Server>.Row.ID(type: type, id: key, zone: zone), json: json, tag: tag)
}

/// A row from the server whose id is the JSON's `"id"`.
func server<Server: SyncableServer>(_ text: String, type: String = "Note", tag: Data?) -> Database<Server>.Row
where Server.Zone == String? {
    let id = JSONRepresentation(text: text)?["id"] ?? .null
    return Database<Server>.Row(id: Database<Server>.Row.ID(type: type, id: id, zone: nil), json: Data(text.utf8), tag: tag)
}

/// A removal from the server of the value of `type` whose id is `key`.
func removal<Server: SyncableServer>(_ key: String, type: String = "Note") -> Database<Server>.Row
where Server.Zone == String? {
    Database<Server>.Row(id: Database<Server>.Row.ID(type: type, id: key, zone: nil), json: nil, tag: nil)
}

extension Database where Server.Zone == String? {
    /// Merges `value` as the server sends it, the only way besides a reference operation to store references.
    func receive(_ value: some Encodable, type: String, id: String, in zone: String? = nil) throws {
        _ = try apply([.merge(serverRow(id, type: type, json: JSONEncoder().encode(value), tag: Data([1]), zone: zone))])
    }
}
