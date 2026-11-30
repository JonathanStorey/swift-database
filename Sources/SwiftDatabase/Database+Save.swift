import Foundation
import Synchronization
import Versioning

#if canImport(os)
import os

private let logger = Logger(subsystem: "SwiftDatabase", category: "Database")
#endif

extension Database {
    /// Saves changes the app made, in one transaction.
    ///
    /// An insertion stores the value and keeps it pending until a sync engine sends it. A removal of a value that
    /// has synced leaves a deletion to send, and a removal of one that never synced removes it outright.
    public func save(_ changes: [Change]) throws(Error) {
        try save(changes, fromServer: false)
    }

    /// Saves changes from a server, in one transaction.
    ///
    /// An insertion merges with any unsynced local changes: each type and property that conforms to `Mergeable`
    /// settles its own conflicts, and every remaining conflict keeps the `mergeStrategy` side. A local deletion
    /// stands against a server edit. A value equal to ours, such as our own upload coming back, ends our unsynced
    /// changes without merging. A removal deletes the value, even one with unsynced changes, but never one created
    /// locally that the server has not had yet.
    ///
    /// A value the type cannot read, such as one from a newer version, is still saved and merged, so a newer
    /// server never loses data. JSON that is not an object is dropped, but its tag is kept, so the next upload of
    /// the value does not conflict. Problems are logged, not thrown.
    public func save(server changes: [Change]) throws(Error) {
        try save(changes, fromServer: true)
    }

    /// Removes everything in `storage`, or in every store when `nil`, or only what it knows of a server when
    /// `keepingValues` is `true`.
    ///
    /// Without values kept, each store's file is deleted along with SQLite's `-wal` and `-shm` files, as a sync
    /// engine needs after an account change or a deleted zone. A store opens empty when next used.
    ///
    /// Keeping values clears every tag and the server's tokens, makes every value pending as new, and drops local
    /// deletions, since the server has nothing left for them to delete, as a sync engine needs after CloudKit's
    /// encrypted data reset.
    public func removeAll(keepingValues: Bool, in storage: Storage? = nil) throws(Error) {
        for each in storage.map({ [$0] }) ?? storages() {
            if keepingValues { try forgetServer(in: each) } else { try removeFiles(of: each) }
        }
    }

    /// Clears every tag in `storage`, makes every value pending as new, and drops local deletions.
    private func forgetServer(in storage: Storage) throws(Error) {
        guard let store = try store(ifExists: storage) else { return }
        try store.connection.withLock { (connection) throws(Error) in
            try connection.transaction { (connection) throws(Error) in
                try connection.execute("DELETE FROM token")
                for columns in try connection.execute(#"SELECT type, key, value FROM "values""#) {
                    guard let type = columns[0], let key = columns[1] else { continue }
                    let id = Row.ID(type: type, key: key, store: storage)
                    guard let current = Stored(value: columns[2], revert: nil).current, current != .null else {
                        if columns[2] != nil { log("unreadable value removed", for: id) }
                        try connection.delete(id)
                        continue
                    }
                    try connection.replace(id, tag: nil, value: columns[2], revert: JSONRepresentation.null.difference(from: current).text)
                }
            }
        }
    }

    /// Saves `changes` with one transaction per store, in the order each store first appears, and `token`'s text in
    /// the same transaction as its store's changes.
    ///
    /// When one store fails, those before it stay saved. Saving the same changes again is harmless, so a sync
    /// engine that retries the whole batch ends in the same state.
    func save(_ changes: [Change], fromServer: Bool, token: (text: String, storage: Storage, scope: String)? = nil) throws(Error) {
        let favoring = mergeStrategy
        var storages: [Storage] = [], groups: [Storage: [Change]] = [:]
        for change in changes {
            let storage = change.row.id.store
            if groups[storage] == nil { storages.append(storage) }
            groups[storage, default: []].append(change)
        }
        // An empty page still moves the token forward.
        if let token, groups[token.storage] == nil { storages.append(token.storage) }
        for storage in storages {
            let changes = groups[storage] ?? []
            let tokenText = token?.storage == storage ? token?.text : nil
            let inserts = tokenText != nil || changes.contains { if case .insert = $0 { true } else { false } }
            // Removals alone never create a store's file.
            guard let store = try inserts ? self.store(storage) : self.store(ifExists: storage) else { continue }
            try store.connection.withLock { (connection) throws(Error) in
                try connection.transaction { (connection) throws(Error) in
                    if let tokenText, let token {
                        try connection.execute("INSERT OR REPLACE INTO token (scope, value) VALUES (?, ?)", [token.scope, tokenText])
                    }
                    if fromServer, !changes.isEmpty { try markSynced(connection) }
                    for change in changes {
                        switch change {
                        case .insert(let row):
                            guard let json = row.json else { preconditionFailure("An insertion has no JSON") }
                            if fromServer {
                                try merge(row, json: json, favoring: favoring, in: connection)
                            } else {
                                try self.store(row, json: json, in: connection)
                            }
                        case .remove(let row):
                            if fromServer {
                                try removeFromServer(row, in: connection)
                            } else {
                                try remove(row, in: connection)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Stores an app value, pending against the last synced value, and keeps the tag.
    ///
    /// Top-level keys the registered type does not declare, such as a newer version's, are kept from the stored
    /// value, so an older app never removes them. A save over a synced value the registered type cannot read, usually
    /// another version's, is ignored, so this app never uploads its own shape over it.
    private func store(_ row: Row, json: Data, in connection: borrowing Connection) throws(Error) {
        guard var value = JSONRepresentation(object: json) else { return log("not a JSON object, ignored", for: row.id) }
        var synced = JSONRepresentation.null
        if let stored = try connection.stored(row.id) {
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
        try connection.update(row.id, value: value.storedText, revert: synced.difference(from: value).text)
    }

    /// Removes an app value: outright when it never synced, otherwise as a deletion to send.
    private func remove(_ row: Row, in connection: borrowing Connection) throws(Error) {
        guard let stored = try connection.stored(row.id), stored.value != nil else { return }
        guard let current = stored.current else {
            log("unreadable value removed locally only", for: row.id)
            return try connection.delete(row.id)
        }
        let synced = stored.synced ?? current
        if stored.synced == nil { log("unreadable local changes, measured from the stored value", for: row.id) }
        if synced == .null {
            try connection.delete(row.id)
        } else {
            try connection.update(row.id, value: nil, revert: synced.difference(from: .null).text)
        }
    }

    /// Removes a value the server deleted, even one with unsynced changes, unless the server never had it: a value
    /// created locally since, such as after our own removal came back, has nothing on the server to remove.
    private func removeFromServer(_ row: Row, in connection: borrowing Connection) throws(Error) {
        if let stored = try connection.stored(row.id), stored.value != nil, stored.revert != nil, stored.synced == .null {
            return
        }
        try connection.delete(row.id)
    }

    /// Merges a server value with any unsynced local changes and stores the server's tag.
    ///
    /// A value the registered type cannot read, with a declared key of another type or missing, is usually a newer
    /// or older version's. It replaces local changes instead of merging, so this app never uploads its own shape
    /// over it. Keys the type does not declare never make a value unreadable, so they still merge.
    private func merge(_ row: Row, json: Data, favoring: KeepMerge<JSONRepresentation>, in connection: borrowing Connection) throws(Error) {
        guard let theirs = JSONRepresentation(object: json) else {
            // The tag still matters: without the server's latest one, our next upload of this value would conflict
            // forever. A row with only a tag reads as missing.
            log("not a JSON object, kept only its tag", for: row.id)
            return try connection.update(row.id, tag: row.tag)
        }
        if theirs["id"] == nil {
            log("no id, saved under the server's key", for: row.id)
        } else if theirs["id"]?.key != row.id.key {
            log("id does not match key, saved under the server's key", for: row.id)
        }
        var readable = true
        if let schema = schemas[row.id.type] {
            readable = schema.contains(theirs)
            if !readable { log("incompatible with schema", for: row.id) }
        } else {
            log("unregistered item saved", for: row.id)
        }

        var value = theirs, revert: JSONDifference? = nil
        if let stored = try connection.stored(row.id), stored.revert != nil {
            if !readable {
                log("replaced local changes, since this app cannot read the server's value", for: row.id)
            } else if stored.value == nil {
                // A local deletion stands, and still reverts to the server's latest value.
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
        try connection.replace(row.id, tag: row.tag, value: value.storedText, revert: revert?.text)
    }

    /// Every change in `storage` the server has not confirmed, as it is sent: an insertion of each pending value
    /// and a removal of each local deletion, with its stored tag.
    func pending(in storage: Storage) throws(Error) -> [Change] {
        guard storage != .inMemory, let store = try store(ifExists: storage) else { return [] }
        let rows = try store.connection.withLock { (connection) throws(Error) in
            try connection.execute(#"""
                SELECT type, key, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END, value
                FROM "values" WHERE revert IS NOT NULL ORDER BY type, key
                """#)
        }
        return rows.compactMap { columns -> Change? in
            guard let type = columns[0], let key = columns[1] else { return nil }
            let id = Row.ID(type: type, key: key, store: storage)
            let tag = columns[2].flatMap(Data.init(hex:))
            guard let value = columns[3] else { return .remove(Row(id: id, json: nil, tag: tag)) }
            return .insert(Row(id: id, json: Data(value.utf8), tag: tag))
        }
    }

    /// Saves the server's confirmation of each change in `sent` that `tags` names, with its new tag, in one
    /// transaction.
    ///
    /// The server now holds exactly what was sent, so it becomes the last synced value. An edit the app made while
    /// the upload was in flight stays pending against it, so it is sent next and never merged twice.
    func confirm(_ tags: [Row.ID: Data?], sent: [Row.ID: Change], in storage: Storage) throws(Error) {
        guard !tags.isEmpty, let store = try store(ifExists: storage) else { return }
        try store.connection.withLock { (connection) throws(Error) in
            try connection.transaction { (connection) throws(Error) in
                try markSynced(connection)
                for (id, tag) in tags {
                    guard let change = sent[id] else {
                        log("confirmed but never sent, ignored", for: id)
                        continue
                    }
                    try confirm(change, tag: tag, in: connection)
                }
            }
        }
    }

    /// Remembers that this store holds something the server has, so when the server's list of stores leaves it out,
    /// it was removed there rather than never sent.
    private func markSynced(_ connection: borrowing Connection) throws(Error) {
        try connection.execute("INSERT OR IGNORE INTO token (scope, value) VALUES ('synced', '')")
    }

    /// Makes what `change` sent the last synced value, with the server's `tag`.
    private func confirm(_ change: Change, tag: Data?, in connection: borrowing Connection) throws(Error) {
        let id = change.row.id
        // What the server now holds: the sent value, or nothing after a removal.
        let theirs: JSONRepresentation
        switch change {
        case .insert(let row):
            guard let value = row.json.flatMap(JSONRepresentation.init(object:)) else {
                return log("sent value is not a JSON object, left pending", for: id)
            }
            theirs = value
        case .remove:
            theirs = .null
        }
        guard let stored = try connection.stored(id) else {
            // A value that never synced and was removed during the upload: the server's new copy must go next.
            guard theirs != .null else { return }
            return try connection.replace(id, tag: tag, value: nil, revert: theirs.difference(from: .null).text)
        }
        guard let current = stored.current else {
            log("unreadable stored value replaced by the confirmed one", for: id)
            return try connection.replace(id, tag: tag, value: theirs.storedText, revert: nil)
        }
        if current == theirs {
            // In sync: a confirmed removal leaves nothing behind.
            if theirs == .null { return try connection.delete(id) }
            return try connection.replace(id, tag: tag, value: stored.value, revert: nil)
        }
        // Edited during the upload. After a removal the server has no record, so no tag applies.
        try connection.replace(id, tag: theirs == .null ? nil : tag, value: stored.value, revert: theirs.difference(from: current).text)
    }

    /// Reports a problem with one item, in the form `(type: "Item", id: "42", store: "work") message`.
    func log(_ message: String, for id: Row.ID) {
        log("(type: \"\(id.type)\", id: \"\(id.key)\", store: \(id.store.logText)) \(message)")
    }

    /// Reports a problem with one store, in the form `(store: "work") message`.
    func log(_ message: String, in storage: Storage) {
        log("(store: \(storage.logText)) \(message)")
    }

    private func log(_ text: String) {
        #if canImport(os)
        logger.debug("\(text, privacy: .public)")
        #else
        FileHandle.standardError.write(Data((text + "\n").utf8))
        #endif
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

private extension Connection {
    /// The identity of `id` within its store as statement arguments.
    func arguments(_ id: Database.Row.ID) -> [(any Sendable)?] {
        [id.type, id.key]
    }

    func stored(_ id: Database.Row.ID) throws(Database.Error) -> Stored? {
        try execute(#"SELECT value, revert FROM "values" WHERE type = ? AND key = ?"#, arguments(id))
            .first.map { Stored(value: $0[0], revert: $0[1]) }
    }

    /// Stores `value` and `revert`, keeping any stored tag.
    func update(_ id: Database.Row.ID, value: String?, revert: String?) throws(Database.Error) {
        try execute(#"""
            INSERT INTO "values" (type, key, value, revert) VALUES (?, ?, ?, ?)
            ON CONFLICT (type, key) DO UPDATE SET value = excluded.value, revert = excluded.revert
            """#, arguments(id) + [value, revert])
    }

    /// Stores `tag`, keeping any stored value and revert.
    func update(_ id: Database.Row.ID, tag: Data?) throws(Database.Error) {
        try execute(#"""
            INSERT INTO "values" (type, key, tag) VALUES (?, ?, ?)
            ON CONFLICT (type, key) DO UPDATE SET tag = excluded.tag
            """#, arguments(id) + [tag])
    }

    /// Stores `tag`, `value` and `revert`.
    func replace(_ id: Database.Row.ID, tag: Data?, value: String?, revert: String?) throws(Database.Error) {
        try execute(
            #"INSERT OR REPLACE INTO "values" (type, key, tag, value, revert) VALUES (?, ?, ?, ?, ?)"#,
            arguments(id) + [tag, value, revert]
        )
    }

    func delete(_ id: Database.Row.ID) throws(Database.Error) {
        try execute(#"DELETE FROM "values" WHERE type = ? AND key = ?"#, arguments(id))
    }
}

extension JSONRepresentation {
    /// The JSON `text` parses to, or `nil` when it is not valid JSON.
    init?(text: String) {
        self.init(data: Data(text.utf8))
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
