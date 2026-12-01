import Foundation
import Synchronization
import Versioning

#if canImport(os)
import os

private let logger = Logger(subsystem: "SwiftDatabase", category: "Database")
#endif

extension Database {
    /// Saves and removals the app makes together, applied by `transaction(_:)` in one SQLite transaction.
    ///
    /// Nothing is written until the closure returns, so a closure that throws leaves the database unchanged.
    public struct Batch: Sendable {
        var rows: [Row] = []

        /// Saves `value` in `zone`, kept pending until the server confirms it.
        ///
        /// - Precondition: `value` encodes as a JSON object.
        public mutating func save<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            rows.append(Row(value, zone: zone))
        }

        /// Saves each of `values` in `zone`.
        public mutating func save<T: Codable & Identifiable>(_ values: [T], in zone: Server.Zone) where T.ID: Codable & Sendable {
            rows += values.map { Row($0, zone: zone) }
        }

        /// Removes `value` from `zone`: outright when it never synced, otherwise as a removal to send.
        public mutating func remove<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            rows.append(Row(removing: T.self, id: value.id, zone: zone))
        }

        /// Removes the value of `type` with `id` from `zone`.
        public mutating func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) where T.ID: Codable & Sendable {
            rows.append(Row(removing: type, id: id, zone: zone))
        }
    }

    /// Runs `body`, then applies every save and removal it made in one transaction, and returns what `body`
    /// returns.
    ///
    /// When `body` throws, nothing is saved.
    public func transaction<Result>(_ body: (inout Batch) throws -> Result) throws -> Result {
        var batch = Batch()
        let result = try body(&batch)
        try apply(batch.rows)
        return result
    }

    /// Saves `value` in `zone`, kept pending until the server confirms it.
    ///
    /// Top-level keys the registered type does not declare, such as a newer version's, are kept from the stored
    /// value, so an older app never removes them. A save over a synced value the registered type cannot read,
    /// usually another version's, is ignored and logged, so this app never uploads its own shape over it.
    ///
    /// - Precondition: `value` encodes as a JSON object.
    public func save<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) throws(Error) where T.ID: Codable & Sendable {
        try apply([Row(value, zone: zone)])
    }

    /// Saves each of `values` in `zone`, in one transaction.
    public func save<T: Codable & Identifiable>(_ values: [T], in zone: Server.Zone) throws(Error) where T.ID: Codable & Sendable {
        try apply(values.map { Row($0, zone: zone) })
    }

    /// Removes `value` from `zone`: outright when it never synced, otherwise as a removal to send.
    public func remove<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) throws(Error) where T.ID: Codable & Sendable {
        try apply([Row(removing: T.self, id: value.id, zone: zone)])
    }

    /// Removes the value of `type` with `id` from `zone`: outright when it never synced, otherwise as a removal to
    /// send.
    public func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) where T.ID: Codable & Sendable {
        try apply([Row(removing: type, id: id, zone: zone)])
    }

    /// The value of `type` with `id` in `zone`, or `nil` when there is none, it was removed, or `type` cannot read
    /// it.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
        let identifier = Server.Identifier(type: String(describing: type), id: id, zone: zone)
        let text = try execute(#"SELECT value FROM "values" WHERE id = ?"#, [identifier.text]).first?.first ?? nil
        guard let text else { return nil }
        do { return try JSONDecoder().decode(type, from: Data(text.utf8)) } catch {
            log("unreadable, fetched as missing", for: identifier)
            return nil
        }
    }

    /// Removes everything, or only what it knows of the server when `keepingValues` is `true`.
    ///
    /// Without values kept, every value and the server's token and account are removed, as a sync engine needs
    /// after an account change.
    ///
    /// Keeping values clears every tag and the server's token, makes every value pending as new, and drops local
    /// removals, since the server has nothing left for them to remove, as a sync engine needs after CloudKit's
    /// encrypted data reset.
    public func removeAll(keepingValues: Bool) throws(Error) {
        try removeAll(keepingValues: keepingValues, by: nil)
    }

    /// Removes everything, or only what it knows of the server when `keepingValues` is `true`, for `author`.
    func removeAll(keepingValues: Bool, by author: String?) throws(Error) {
        try write(by: author) { (connection, ids) throws(Error) in
            guard keepingValues else {
                ids = Set(try connection.execute(#"SELECT id FROM "values""#).compactMap { $0[0].flatMap(Server.Identifier.init(text:)) })
                try connection.execute(#"DELETE FROM "values""#)
                try connection.execute("DELETE FROM sync")
                return
            }
            try connection.execute("DELETE FROM sync WHERE name IN ('token', 'zones')")
            try forget(where: "1", [], in: connection, removing: &ids)
        }
    }

    /// Removes every value in `zone`, or only what it knows of the server there when `keepingValues` is `true`, for
    /// `author`.
    func removeAll(keepingValues: Bool, in zone: Server.Zone, by author: String?) throws(Error) {
        guard keepingValues else { return try removeValues(in: zone, by: author) }
        let (condition, arguments) = Self.condition(for: zone)
        try write(by: author) { (connection, ids) throws(Error) in
            try forget(where: condition, arguments, in: connection, removing: &ids)
        }
    }

    /// Forgets the server's copy of each of `ids`, for `author`.
    func forget(_ ids: some Collection<Server.Identifier>, by author: String?) throws(Error) {
        guard !ids.isEmpty else { return }
        let list = Self.list(ids)
        try write(by: author) { (connection, ids) throws(Error) in
            try forget(where: "id IN (SELECT value FROM json_each(?))", [list], in: connection, removing: &ids)
        }
    }

    /// Drops the tag of each value matching `condition` and makes it pending as new, and removes each local removal
    /// or unreadable value among them, since the server has nothing left for it, adding those to `ids`.
    private func forget(where condition: String, _ arguments: [(any Sendable)?], in connection: borrowing Connection, removing ids: inout Set<Server.Identifier>) throws(Error) {
        for columns in try connection.execute(#"SELECT id, value FROM "values" WHERE "# + condition, arguments) {
            guard let key = columns[0] else { continue }
            guard let current = Stored(value: columns[1], revert: nil).current, current != .null else {
                if columns[1] != nil { log("\(key) unreadable value removed") }
                try connection.delete(key)
                if let id = Server.Identifier(text: key) { ids.insert(id) }
                continue
            }
            try connection.replace(key, tag: nil, value: columns[1], revert: JSONRepresentation.null.difference(from: current).text)
        }
    }

    /// Returns each of `ids` with unconfirmed changes to its last synced value, or removes it when it never synced, for
    /// `author`.
    func revert(_ ids: some Collection<Server.Identifier>, by author: String?) throws(Error) {
        guard !ids.isEmpty else { return }
        let list = Self.list(ids)
        try write(by: author) { (connection, ids) throws(Error) in
            let rows = try connection.execute(#"""
                SELECT id, value, revert FROM "values" WHERE revert IS NOT NULL AND id IN (SELECT value FROM json_each(?))
                """#, [list])
            for columns in rows {
                guard let key = columns[0] else { continue }
                guard let synced = Stored(value: columns[1], revert: columns[2]).synced else {
                    log("\(key) unreadable local changes, not reverted")
                    continue
                }
                if synced == .null {
                    try connection.delete(key)
                } else {
                    try connection.update(key, value: synced.storedText, revert: nil)
                }
                if let id = Server.Identifier(text: key) { ids.insert(id) }
            }
        }
    }

    /// The SQL condition, and its arguments, that match every value in `zone`.
    private static func condition(for zone: Server.Zone) -> (String, [(any Sendable)?]) {
        let json = JSONRepresentation(identifier: zone)
        return json == .null ? ("id -> '$.zone' IS NULL", []) : ("id -> '$.zone' = json(?)", [json.text])
    }

    /// `ids` as one JSON array of their stored text, for SQLite's `json_each`.
    private static func list(_ ids: some Collection<Server.Identifier>) -> String {
        JSONRepresentation(identifier: ids.map(\.text)).text
    }

    /// Removes every value in `zone`, including changes not sent yet, for `author`.
    func removeValues(in zone: Server.Zone, by author: String?) throws(Error) {
        let (condition, arguments) = Self.condition(for: zone)
        try write(by: author) { (connection, ids) throws(Error) in
            ids = Set(try connection.execute(#"SELECT id FROM "values" WHERE "# + condition, arguments).compactMap { $0[0].flatMap(Server.Identifier.init(text:)) })
            try connection.execute(#"DELETE FROM "values" WHERE "# + condition, arguments)
        }
    }

    /// Saves rows from the app in one transaction: a row with JSON saves its value, and one without removes it.
    func apply(_ rows: [Row]) throws(Error) {
        guard !rows.isEmpty else { return }
        try write(by: nil) { (connection, ids) throws(Error) in
            for row in rows {
                if let json = row.json {
                    try store(row, json: json, in: connection)
                } else {
                    try remove(row, in: connection)
                }
            }
            ids = Set(rows.map(\.id))
        }
    }

    /// Saves rows from the server, and `token`'s text when there is one, in one transaction.
    ///
    /// A row with JSON merges with any unsynced local changes: each type and property that conforms to `Mergeable`
    /// settles its own conflicts, and every remaining conflict keeps the `mergeStrategy` side. A local removal
    /// stands against a server edit. A value equal to ours, such as our own upload coming back, ends our unsynced
    /// changes without merging. A row without JSON removes the value, even one with unsynced changes, but never one
    /// created locally that the server has not had yet.
    ///
    /// A value the type cannot read, such as one from a newer version, is still saved and replaces local changes,
    /// so a newer server never loses data. JSON that is not an object is dropped, but its tag is kept, so the next
    /// upload of the value does not conflict. Problems are logged, not thrown. Saving the same rows again is
    /// harmless.
    func save(server rows: [Row], token: String? = nil) throws(Error) {
        let favoring = mergeStrategy
        try write(by: serverAuthor) { (connection, ids) throws(Error) in
            if let token {
                try connection.execute("INSERT OR REPLACE INTO sync (name, value) VALUES ('token', ?)", [token])
            }
            for row in rows {
                if let json = row.json {
                    try merge(row, json: json, favoring: favoring, in: connection)
                } else {
                    try removeFromServer(row, in: connection)
                }
            }
            ids = Set(rows.map(\.id))
        }
    }

    /// Stores an app value, pending against the last synced value, and keeps the tag.
    private func store(_ row: Row, json: Data, in connection: borrowing Connection) throws(Error) {
        guard var value = JSONRepresentation(object: json) else { return log("not a JSON object, ignored", for: row.id) }
        let key = row.id.text
        var synced = JSONRepresentation.null
        if let stored = try connection.stored(key) {
            if let base = stored.synced, base != .null, let schema = schemas[row.id.type], !schema.contains(base) {
                return log("not saved, since the server's value is another version's that this app cannot read", for: row.id)
            }
            if let current = stored.current {
                value = value.keeping(current, outside: schemas[row.id.type])
                if let base = stored.synced { synced = base } else {
                    log("unreadable local changes, measured from the stored value", for: row.id)
                    synced = current
                }
            } else {
                log("unreadable stored value replaced, saved as new", for: row.id)
            }
        }
        try connection.update(key, value: value.storedText, revert: synced.difference(from: value).text)
    }

    /// Removes an app value: outright when it never synced, otherwise as a removal to send.
    private func remove(_ row: Row, in connection: borrowing Connection) throws(Error) {
        let key = row.id.text
        guard let stored = try connection.stored(key), stored.value != nil else { return }
        guard let current = stored.current else {
            log("unreadable value removed locally only", for: row.id)
            return try connection.delete(key)
        }
        let synced = stored.synced ?? current
        if stored.synced == nil { log("unreadable local changes, measured from the stored value", for: row.id) }
        if synced == .null {
            try connection.delete(key)
        } else {
            try connection.update(key, value: nil, revert: synced.difference(from: .null).text)
        }
    }

    /// Removes a value the server removed, even one with unsynced changes, unless the server never had it: a value
    /// created locally since, such as after our own removal came back, has nothing on the server to remove.
    private func removeFromServer(_ row: Row, in connection: borrowing Connection) throws(Error) {
        let key = row.id.text
        if let stored = try connection.stored(key), stored.value != nil, stored.revert != nil, stored.synced == .null {
            return
        }
        try connection.delete(key)
    }

    /// Merges a server value with any unsynced local changes and stores the server's tag.
    ///
    /// A value the registered type cannot read, with a declared key of another type or missing, is usually a newer
    /// or older version's. It replaces local changes instead of merging, so this app never uploads its own shape
    /// over it. Keys the type does not declare never make a value unreadable, so they still merge.
    private func merge(_ row: Row, json: Data, favoring: KeepMerge<JSONRepresentation>, in connection: borrowing Connection) throws(Error) {
        let key = row.id.text
        guard let theirs = JSONRepresentation(object: json) else {
            // The tag still matters: without the server's latest one, our next upload of this value would conflict
            // forever. A row with only a tag reads as missing.
            log("not a JSON object, kept only its tag", for: row.id)
            return try connection.update(key, tag: row.tag)
        }
        var readable = true
        if let schema = schemas[row.id.type] {
            readable = schema.contains(theirs)
            if !readable { log("incompatible with schema", for: row.id) }
        } else {
            log("unregistered item saved", for: row.id)
        }

        var value = theirs, revert: JSONDifference? = nil
        if let stored = try connection.stored(key), stored.revert != nil {
            if !readable {
                log("replaced local changes, since this app cannot read the server's value", for: row.id)
            } else if stored.value == nil {
                // A local removal stands, and still reverts to the server's latest value.
                value = .null
                revert = theirs.difference(from: .null)
            } else if stored.current == theirs {
                // The server already has our value, usually our own upload coming back. Merging it would apply our
                // changes twice, such as a sum counting our increment again.
            } else if let ours = stored.current, let base = stored.synced {
                var strategy = merges[row.id.type] ?? DefaultMerge<JSONRepresentation>(using: nil)
                strategy.favoring = favoring
                // A value created locally and never synced has no common ancestor.
                // With a side, the strategy settles every conflict, so keeping ours is only a guard.
                let merged = (try? base == .null
                    ? strategy.merge(ours: ours, theirs: theirs)
                    : strategy.merge(base: base, ours: ours, theirs: theirs)) ?? ours
                value = merged
                revert = theirs.difference(from: merged)
            } else {
                log("unreadable local changes, kept server", for: row.id)
            }
        }
        try connection.replace(key, tag: row.tag, value: value.storedText, revert: revert?.text)
    }

    /// Every change the server has not confirmed, as it is sent: a row with the JSON of each pending value, and
    /// one without JSON for each local removal, with its stored tag.
    func pending() throws(Error) -> [Row] {
        try rows(where: "revert IS NOT NULL")
    }

    /// The change for each of `ids` the server has not confirmed, leaving out those with none.
    func fetch(pending ids: some Collection<Server.Identifier>) throws(Error) -> [Row] {
        guard !ids.isEmpty else { return [] }
        return try rows(where: "revert IS NOT NULL AND id IN (SELECT value FROM json_each(?))", [Self.list(ids)])
    }

    /// The stored row for `id`, or `nil` when there is none.
    func fetch(id: Server.Identifier) throws(Error) -> Row? {
        try rows(where: "id = ?", [id.text]).first
    }

    /// Each stored row matching `condition`, in identifier order, with its stored tag.
    private func rows(where condition: String, _ arguments: [(any Sendable)?] = []) throws(Error) -> [Row] {
        let rows = try execute(#"""
            SELECT id, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END, value
            FROM "values" WHERE \#(condition) ORDER BY id
            """#, arguments)
        return rows.compactMap { columns -> Row? in
            guard let key = columns[0] else { return nil }
            guard let id = Server.Identifier(text: key) else {
                log("\(key) unreadable identifier, left out")
                return nil
            }
            return Row(id: id, json: columns[2].map { Data($0.utf8) }, tag: columns[1].flatMap(Data.init(hex:)))
        }
    }

    /// Saves the server's confirmation of each of `rows`, as it was sent, with the server's new tag, in one
    /// transaction.
    ///
    /// The server now holds exactly what was sent, so it becomes the last synced value. An edit the app made while
    /// the upload was in flight stays pending against it, so it is sent next and never merged twice.
    ///
    /// Returns the rows it could not confirm, which stay pending.
    func confirm(_ rows: [Row]) throws(Error) -> [Row] {
        guard !rows.isEmpty else { return [] }
        return try connection.withLock { (connection) throws(Error) in
            try connection.transaction { (connection) throws(Error) in
                var unconfirmed: [Row] = []
                for row in rows {
                    if try !confirm(row, tag: row.tag, in: connection) { unconfirmed.append(row) }
                }
                return unconfirmed
            }
        }
    }

    /// Makes what `sent` sent the last synced value, with the server's `tag`, and returns whether it could.
    private func confirm(_ sent: Row, tag: Data?, in connection: borrowing Connection) throws(Error) -> Bool {
        let key = sent.id.text
        // What the server now holds: the sent value, or nothing after a removal.
        let theirs: JSONRepresentation
        if let json = sent.json {
            guard let value = JSONRepresentation(object: json) else {
                log("sent value is not a JSON object, left pending", for: sent.id)
                return false
            }
            theirs = value
        } else {
            theirs = .null
        }
        guard let stored = try connection.stored(key) else {
            // A value that never synced and was removed during the upload: the server's new copy must go next.
            if theirs != .null { try connection.replace(key, tag: tag, value: nil, revert: theirs.difference(from: .null).text) }
            return true
        }
        guard let current = stored.current else {
            log("unreadable stored value replaced by the confirmed one", for: sent.id)
            try connection.replace(key, tag: tag, value: theirs.storedText, revert: nil)
            return true
        }
        if current == theirs {
            // In sync: a confirmed removal leaves nothing behind.
            if theirs == .null {
                try connection.delete(key)
            } else {
                try connection.replace(key, tag: tag, value: stored.value, revert: nil)
            }
            return true
        }
        // Edited during the upload. After a removal the server has no record, so no tag applies.
        try connection.replace(key, tag: theirs == .null ? nil : tag, value: stored.value, revert: theirs.difference(from: current).text)
        return true
    }

    /// Reports a problem with one value, in the form `{"id":"42","type":"Item"} message`.
    func log(_ message: String, for id: Server.Identifier) {
        log("\(id.text) \(message)")
    }

    /// Reports a problem.
    func log(_ text: String) {
        #if canImport(os)
        logger.debug("\(text, privacy: .public)")
        #else
        FileHandle.standardError.write(Data((text + "\n").utf8))
        #endif
    }
}

extension Database.Row {
    /// A row from the app that saves `value` in `zone`.
    ///
    /// - Precondition: `value` encodes as JSON.
    init<T: Codable & Identifiable>(_ value: T, zone: Server.Zone) where T.ID: Codable & Sendable {
        let json: Data
        do { json = try JSONEncoder().encode(value) } catch { preconditionFailure("Cannot encode \(T.self): \(error)") }
        self.init(id: Server.Identifier(type: String(describing: T.self), id: value.id, zone: zone), json: json, tag: nil)
    }

    /// A row from the app that removes the value of `type` with `id` from `zone`.
    init<T: Identifiable>(removing type: T.Type, id: T.ID, zone: Server.Zone) where T.ID: Codable & Sendable {
        self.init(id: Server.Identifier(type: String(describing: type), id: id, zone: zone), json: nil, tag: nil)
    }
}

extension Database where Server.Identifier.Zone: ExpressibleByNilLiteral {
    /// Saves `value` in the default zone.
    public func save<T: Codable & Identifiable>(_ value: T) throws(Error) where T.ID: Codable & Sendable {
        try save(value, in: nil)
    }

    /// Saves each of `values` in the default zone, in one transaction.
    public func save<T: Codable & Identifiable>(_ values: [T]) throws(Error) where T.ID: Codable & Sendable {
        try save(values, in: nil)
    }

    /// Removes `value` from the default zone.
    public func remove<T: Codable & Identifiable>(_ value: T) throws(Error) where T.ID: Codable & Sendable {
        try remove(value, in: nil)
    }

    /// Removes the value of `type` with `id` from the default zone.
    public func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) where T.ID: Codable & Sendable {
        try remove(type, id: id, in: nil)
    }

    /// The value of `type` with `id` in the default zone.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) -> T? where T.ID: Codable & Sendable {
        try fetch(type, id: id, in: nil)
    }
}

extension Database.Batch where Server.Identifier.Zone: ExpressibleByNilLiteral {
    /// Saves `value` in the default zone.
    public mutating func save<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        save(value, in: nil)
    }

    /// Saves each of `values` in the default zone.
    public mutating func save<T: Codable & Identifiable>(_ values: [T]) where T.ID: Codable & Sendable {
        save(values, in: nil)
    }

    /// Removes `value` from the default zone.
    public mutating func remove<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        remove(value, in: nil)
    }

    /// Removes the value of `type` with `id` from the default zone.
    public mutating func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Codable & Sendable {
        remove(type, id: id, in: nil)
    }
}

extension Database where Server.Identifier.Zone == DefaultZone {
    /// Saves `value` in the default zone.
    public func save<T: Codable & Identifiable>(_ value: T) throws(Error) where T.ID: Codable & Sendable {
        try save(value, in: .default)
    }

    /// Saves each of `values` in the default zone, in one transaction.
    public func save<T: Codable & Identifiable>(_ values: [T]) throws(Error) where T.ID: Codable & Sendable {
        try save(values, in: .default)
    }

    /// Removes `value` from the default zone.
    public func remove<T: Codable & Identifiable>(_ value: T) throws(Error) where T.ID: Codable & Sendable {
        try remove(value, in: .default)
    }

    /// Removes the value of `type` with `id` from the default zone.
    public func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) where T.ID: Codable & Sendable {
        try remove(type, id: id, in: .default)
    }

    /// The value of `type` with `id` in the default zone.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) -> T? where T.ID: Codable & Sendable {
        try fetch(type, id: id, in: .default)
    }
}

extension Database.Batch where Server.Identifier.Zone == DefaultZone {
    /// Saves `value` in the default zone.
    public mutating func save<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        save(value, in: .default)
    }

    /// Saves each of `values` in the default zone.
    public mutating func save<T: Codable & Identifiable>(_ values: [T]) where T.ID: Codable & Sendable {
        save(values, in: .default)
    }

    /// Removes `value` from the default zone.
    public mutating func remove<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        remove(value, in: .default)
    }

    /// Removes the value of `type` with `id` from the default zone.
    public mutating func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Codable & Sendable {
        remove(type, id: id, in: .default)
    }
}

/// A stored row's value and revert, as text.
private struct Stored {
    let value: String?
    let revert: String?

    /// The current value, `null` for a deletion, or `nil` when the stored text is not a JSON object.
    var current: JSONRepresentation? {
        guard let value else { return .null }
        return JSONRepresentation(object: Data(value.utf8))
    }

    /// The value at the last sync, `null` when it never synced, or `nil` when it cannot be read.
    var synced: JSONRepresentation? {
        guard let current else { return nil }
        guard let revert else { return current }
        return JSONDifference(text: revert).flatMap { current.applying($0) }
    }
}

/// Each function takes the identifier's stored text as `key`.
private extension Connection {
    func stored(_ key: String) throws(DatabaseError) -> Stored? {
        try execute(#"SELECT value, revert FROM "values" WHERE id = ?"#, [key])
            .first.map { Stored(value: $0[0], revert: $0[1]) }
    }

    /// Stores `value` and `revert`, keeping any stored tag.
    func update(_ key: String, value: String?, revert: String?) throws(DatabaseError) {
        try execute(#"""
            INSERT INTO "values" (id, value, revert) VALUES (?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET value = excluded.value, revert = excluded.revert
            """#, [key, value, revert])
    }

    /// Stores `tag`, keeping any stored value and revert.
    func update(_ key: String, tag: Data?) throws(DatabaseError) {
        try execute(#"""
            INSERT INTO "values" (id, tag) VALUES (?, ?)
            ON CONFLICT (id) DO UPDATE SET tag = excluded.tag
            """#, [key, tag])
    }

    /// Stores `tag`, `value` and `revert`.
    func replace(_ key: String, tag: Data?, value: String?, revert: String?) throws(DatabaseError) {
        try execute(#"INSERT OR REPLACE INTO "values" (id, tag, value, revert) VALUES (?, ?, ?, ?)"#, [key, tag, value, revert])
    }

    func delete(_ key: String) throws(DatabaseError) {
        try execute(#"DELETE FROM "values" WHERE id = ?"#, [key])
    }
}

extension JSONRepresentation {
    /// The JSON `text` parses to, or `nil` when it is not valid JSON.
    init?(text: String) {
        self.init(data: Data(text.utf8))
    }

    /// The JSON `data` parses to, or `nil` when it is not valid JSON.
    init?(data: Data) {
        guard let value = try? JSONDecoder().decode(JSONRepresentation.self, from: data) else { return nil }
        self = value
    }
}

private extension JSONRepresentation {
    /// The JSON object `data` parses to, or `nil` when it is not valid JSON or not an object.
    init?(object data: Data) {
        guard let value = JSONRepresentation(data: data), case .object = value else { return nil }
        self = value
    }

    /// The text stored for this value: `NULL` for a deletion.
    var storedText: String? { self == .null ? nil : description }

    /// This object with each top-level key of `stored` that `schema` does not declare and this object lacks.
    ///
    /// With no object schema, every key is declared, so nothing is kept.
    func keeping(_ stored: JSONRepresentation, outside schema: JSONSchema?) -> JSONRepresentation {
        guard case .object(var object) = self, case .object(let old) = stored, case .object(let properties)? = schema
        else { return self }
        for (key, value) in old where !properties.contains(where: { $0.key == key }) && !object.contains(where: { $0.key == key }) {
            object.append((key: key, value: value))
        }
        return .object(object)
    }
}

private extension JSONDifference {
    /// The difference `text` encodes, or `nil` when it cannot be read.
    init?(text: String) {
        guard let value = try? JSONDecoder().decode(JSONDifference.self, from: Data(text.utf8)) else { return nil }
        self = value
    }

    /// The difference encoded as JSON text with sorted keys, so equal differences store the same text, or `nil`
    /// when it is empty.
    var text: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard !isEmpty, let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension Data {
    /// The bytes `hex` spells, two hex digits each, or `nil` when it is not hex.
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}
