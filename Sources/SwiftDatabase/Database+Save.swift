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
    /// stands against a server edit. A removal deletes the value, even one with unsynced changes.
    ///
    /// A change from `pendingChanges()` that the server accepted is handed back here with its new `tag`.
    ///
    /// JSON the type cannot read is still saved, so a newer server never loses data. Problems are logged, not thrown.
    public func save(server changes: [Change]) throws(Error) {
        try save(changes, fromServer: true)
    }

    /// Up to `limit` changes that have not synced, or all of them when `limit` is `nil`, ready for a sync engine
    /// to send.
    public func pendingChanges(limit: Int? = nil) throws(Error) -> [Change] {
        var changes: [Change] = []
        for name in partitionNames() {
            let remaining = limit.map { $0 - changes.count } ?? -1
            if remaining == 0 { break }
            guard let partition = try self.partition(ifExists: name) else { continue }
            let rows = try partition.connection.withLock { (connection) throws(Error) in
                try connection.execute(#"""
                    SELECT type, key, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END, value, revert
                    FROM "values" WHERE revert IS NOT NULL LIMIT \#(remaining)
                    """#)
            }
            changes += rows.compactMap { columns in
                guard let type = columns[0], let key = columns[1],
                      let revert = columns[4].flatMap(JSONDifference.init(text:)) else { return nil }
                let row = Row(
                    id: Row.ID(type: type, key: key, in: name),
                    json: columns[3].map { Data($0.utf8) },
                    tag: columns[2].flatMap(Data.init(hex:)),
                    revert: revert
                )
                return row.json == nil ? .remove(row) : .insert(row)
            }
        }
        return changes
    }

    /// Saves `changes` with one transaction per partition, in the order each partition first appears.
    ///
    /// When one partition fails, those before it stay saved. Saving the same changes again is harmless, so a sync
    /// engine that retries the whole batch ends in the same state.
    private func save(_ changes: [Change], fromServer: Bool) throws(Error) {
        let favoring = mergeStrategy
        var names: [String?] = [], groups: [String?: [Change]] = [:]
        for change in changes {
            let name = change.row.id.partition
            if groups[name] == nil { names.append(name) }
            groups[name, default: []].append(change)
        }
        for name in names {
            let changes = groups[name] ?? []
            let inserts = changes.contains { if case .insert = $0 { true } else { false } }
            // Removals alone never create a partition's file.
            guard let partition = try inserts ? self.partition(name) : self.partition(ifExists: name) else { continue }
            try partition.connection.withLock { (connection) throws(Error) in
                try connection.transaction { (connection) throws(Error) in
                    for change in changes {
                        switch change {
                        case .insert(let row):
                            guard let json = row.json else { preconditionFailure("An insertion has no JSON") }
                            if row.isPending {
                                try confirm(row, sent: json, in: connection)
                            } else if fromServer {
                                try merge(row, json: json, favoring: favoring, in: connection)
                            } else {
                                try store(row, json: json, in: connection)
                            }
                        case .remove(let row):
                            if row.isPending {
                                try confirmRemoval(of: row, in: connection)
                            } else if fromServer {
                                try connection.delete(row.id)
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
    private func store(_ row: Row, json: Data, in connection: borrowing Connection) throws(Error) {
        guard let value = JSONRepresentation(data: json) else { return log("invalid JSON", for: row.id) }
        var synced = JSONRepresentation.null
        if let stored = try connection.stored(row.id) {
            if let base = stored.synced { synced = base } else {
                log("unreadable local changes, measured from the stored value", for: row.id)
                synced = stored.current ?? .null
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
        if synced == .null {
            try connection.delete(row.id)
        } else {
            try connection.update(row.id, value: nil, revert: synced.difference(from: .null).text)
        }
    }

    /// Merges a server value with any unsynced local changes and stores the server's tag.
    private func merge(_ row: Row, json: Data, favoring: KeepMerge<JSONRepresentation>, in connection: borrowing Connection) throws(Error) {
        guard let theirs = JSONRepresentation(data: json) else {
            log("invalid JSON stored as is", for: row.id)
            return try connection.replace(row.id, tag: row.tag, value: String(decoding: json, as: UTF8.self), revert: nil)
        }
        if theirs["id"]?.key != row.id.key { log("id does not match key", for: row.id) }
        if let schema = schemas[row.id.type] {
            if !schema.contains(theirs) { log("incompatible with schema", for: row.id) }
        } else {
            log("unregistered item saved", for: row.id)
        }

        var value = theirs, revert: JSONDifference? = nil
        if let stored = try connection.stored(row.id), stored.revert != nil {
            if stored.value == nil {
                // A local deletion stands, and still reverts to the server's latest value.
                value = .null
                revert = theirs.difference(from: .null)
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

    /// Records that the server accepted `sent`: stores its new tag, and keeps pending only what changed since.
    private func confirm(_ row: Row, sent json: Data, in connection: borrowing Connection) throws(Error) {
        guard let sent = JSONRepresentation(data: json) else { return log("invalid JSON", for: row.id) }
        // A value removed while it was in flight still exists on the server, so its deletion is pending.
        let current = try connection.stored(row.id).map { $0.current ?? sent } ?? .null
        try connection.replace(row.id, tag: row.tag, value: current.storedText, revert: sent.difference(from: current).text)
    }

    /// Records that the server accepted a deletion. A value created again while it was in flight is kept, to send
    /// as new.
    private func confirmRemoval(of row: Row, in connection: borrowing Connection) throws(Error) {
        guard let stored = try connection.stored(row.id) else { return }
        guard stored.value != nil, let current = stored.current else { return try connection.delete(row.id) }
        try connection.replace(row.id, tag: nil, value: stored.value, revert: JSONRepresentation.null.difference(from: current).text)
    }

    /// Reports a problem with one item, in the form `(type: "Item", id: "42", partition: nil) message`.
    func log(_ message: String, for id: Row.ID) {
        let text = "(type: \"\(id.type)\", id: \"\(id.key)\", partition: \(id.partition.quoted)) \(message)"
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

    /// The current value, `null` for a deletion, or `nil` when the stored text is not valid JSON.
    var current: JSONRepresentation? {
        guard let value else { return .null }
        return JSONRepresentation(text: value)
    }

    /// The value at the last sync, `null` when it never synced, or `nil` when it cannot be read.
    var synced: JSONRepresentation? {
        guard let current else { return nil }
        guard let revert else { return current }
        return JSONDifference(text: revert).flatMap { current.applying($0) }
    }
}

private extension Connection {
    /// The identity of `id` within its partition as statement arguments.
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
    /// The text stored for this value: `NULL` for a deletion.
    var storedText: String? { self == .null ? nil : description }
}

private extension JSONDifference {
    /// The difference `text` encodes, or `nil` when it cannot be read.
    init?(text: String) {
        guard let value = try? JSONDecoder().decode(JSONDifference.self, from: Data(text.utf8)) else { return nil }
        self = value
    }

    /// The difference encoded as JSON text, or `nil` when it is empty.
    var text: String? {
        guard !isEmpty, let data = try? JSONEncoder().encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension Data {
    /// The bytes `hex` spells, two hexadecimal digits each, or `nil` when it is not valid.
    init?(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

private extension String? {
    /// The text in quotes, or `nil`.
    var quoted: String { map { "\"\($0)\"" } ?? "nil" }
}
