import CSQLite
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
        /// The registered schemas, to find the key a reference's key path reads.
        let schemas: [String: JSONSchema]
        var changes: [Change] = []

        /// One change the app makes, applied in order.
        enum Change: Sendable {
            /// Saves a row with JSON, or removes one without.
            case row(Row)
            /// Saves a row with its reference at `key` set to `target`, which must be stored.
            case setting(Row, key: String, target: Row.ID)
            /// Clears the stored `holder`'s reference at `key` when it points at `target`.
            case clearing(Row.ID, key: String, target: Row.ID)
        }

        /// Saves `value` in `zone`, kept pending until the server confirms it.
        ///
        /// - Precondition: `value` encodes as a JSON object.
        public mutating func save<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes.append(.row(Row(value, zone: zone)))
        }

        /// Saves each of `values` in `zone`.
        public mutating func save<T: Codable & Identifiable>(_ values: [T], in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes += values.map { .row(Row($0, zone: zone)) }
        }

        /// Removes `value` from `zone`: outright when it never synced, otherwise as a removal to send.
        public mutating func remove<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes.append(.row(Row(removing: T.self, id: value.id, zone: zone)))
        }

        /// Removes the value of `type` with `id` from `zone`.
        public mutating func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes.append(.row(Row(removing: type, id: id, zone: zone)))
        }

        /// Saves `value` in `zone` with its `@Reference` at `keyPath` pointing at `reference`, which must be stored
        /// in the same zone by the time this change applies, such as by an earlier save in this batch.
        ///
        /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when `keyPath` is not a `@Reference` to `Target`. A target
        ///   missing when the batch applies throws `SQLITE_CONSTRAINT` from `transaction(_:)`, which saves nothing.
        public mutating func save<T: Codable & Identifiable, Target: Identifiable>(_ value: T, to reference: Target, at keyPath: KeyPath<T, Target.ID?>, in zone: Server.Zone) throws(Error)
        where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let key = try schemas.referenceKey(keyPath, to: Target.self)
            changes.append(.setting(Row(value, zone: zone), key: key, target: Row.ID(type: String(describing: Target.self), id: reference.id, zone: zone)))
        }

        /// Removes the `@Reference` at `keyPath` from the stored `value` in `zone` when it points at `reference`.
        ///
        /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when `keyPath` is not a `@Reference` to `Target`.
        public mutating func remove<T: Codable & Identifiable, Target: Identifiable>(_ value: T, from reference: Target, at keyPath: KeyPath<T, Target.ID?>, in zone: Server.Zone) throws(Error)
        where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let key = try schemas.referenceKey(keyPath, to: Target.self)
            let holder = Row.ID(type: String(describing: T.self), id: value.id, zone: zone)
            changes.append(.clearing(holder, key: key, target: Row.ID(type: String(describing: Target.self), id: reference.id, zone: zone)))
        }
    }

    /// Runs `body`, then applies every save and removal it made in one transaction, and returns what `body`
    /// returns.
    ///
    /// When `body` throws, nothing is saved.
    public func transaction<Result>(_ body: (inout Batch) throws -> Result) throws -> Result {
        var batch = Batch(schemas: schemas)
        let result = try body(&batch)
        try apply(batch.changes)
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
        let identifier = Row.ID(type: String(describing: type), id: id, zone: zone)
        let text = try execute(#"SELECT value FROM "values" WHERE id = ?"#, [identifier.text]).first?.first ?? nil
        guard let text else { return nil }
        let decoder = JSONDecoder()
        decoder.userInfo[.zone] = (try? JSONRepresentation(identifier.zone)) ?? .null
        do { return try decoder.decode(type, from: resolvingAssets(in: Data(text.utf8), type: identifier.type)) } catch {
            log("unreadable, fetched as missing", for: identifier)
            return nil
        }
    }

    /// Saves `value` in `zone` with its `@Reference` at `keyPath` pointing at `reference`, which must already be
    /// stored in the same zone. The only way the app sets a reference.
    ///
    /// ```swift
    /// try database.save(note, to: folder, at: \.folderID)
    /// ```
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when `keyPath` is not a `@Reference` to `Target`, and with
    ///   `SQLITE_CONSTRAINT` when `reference` is not stored in `zone`.
    public func save<T: Codable & Identifiable, Target: Identifiable>(_ value: T, to reference: Target, at keyPath: KeyPath<T, Target.ID?>, in zone: Server.Zone) throws(Error)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        var batch = Batch(schemas: schemas)
        try batch.save(value, to: reference, at: keyPath, in: zone)
        try apply(batch.changes)
    }

    /// Removes the `@Reference` at `keyPath` from the stored `value` in `zone` when it points at `reference`, as a
    /// change to send, and does nothing otherwise. Only the reference changes, not the rest of the stored value.
    ///
    /// ```swift
    /// try database.remove(note, from: folder, at: \.folderID)
    /// ```
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when `keyPath` is not a `@Reference` to `Target`.
    public func remove<T: Codable & Identifiable, Target: Identifiable>(_ value: T, from reference: Target, at keyPath: KeyPath<T, Target.ID?>, in zone: Server.Zone) throws(Error)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        var batch = Batch(schemas: schemas)
        try batch.remove(value, from: reference, at: keyPath, in: zone)
        try apply(batch.changes)
    }

    /// Removes everything, or only what it knows of the server when `keepingValues` is `true`.
    ///
    /// Without values kept, every value and every server token are removed, as a sync engine needs
    /// after an account change.
    ///
    /// Keeping values clears every tag and the server's token, makes every value pending as new, and drops local
    /// removals, since the server has nothing left for them to remove, as a sync engine needs after CloudKit's
    /// encrypted data reset.
    public func removeAll(keepingValues: Bool) throws(Error) {
        try write(by: nil) { (connection, ids) throws(Error) in
            try connection.execute("DELETE FROM sync")
            if keepingValues {
                try rebase(where: "1", [], in: connection, changing: &ids)
            } else {
                try delete(where: "1", [], in: connection, changing: &ids)
            }
        }
        try removeUnusedAssets()
    }

    /// Moves the base of each row matching `condition` to nothing: its tag is dropped and its value is pending as
    /// new, and each local removal or unreadable value among them is deleted, since the server has nothing left for
    /// it, adding those to `ids`.
    private func rebase(where condition: String, _ arguments: [(any Sendable)?], in connection: borrowing Connection, changing ids: inout Set<Row.ID>) throws(Error) {
        for columns in try connection.execute(#"SELECT id, value FROM "values" WHERE "# + condition, arguments) {
            guard let key = columns[0] else { continue }
            guard let current = Stored(value: columns[1], revert: nil).current, current != .null else {
                if columns[1] != nil { log("\(key) unreadable value removed") }
                try connection.delete(key)
                if let id = Row.ID(text: key) { ids.insert(id) }
                continue
            }
            try connection.replace(key, tag: nil, value: columns[1], revert: JSONRepresentation.null.difference(from: current).text)
        }
    }

    /// Deletes each row matching `condition`, adding them to `ids`.
    private func delete(where condition: String, _ arguments: [(any Sendable)?], in connection: borrowing Connection, changing ids: inout Set<Row.ID>) throws(Error) {
        ids.formUnion(try connection.execute(#"SELECT id FROM "values" WHERE "# + condition, arguments).compactMap { $0[0].flatMap(Row.ID.init(text:)) })
        try connection.execute(#"DELETE FROM "values" WHERE "# + condition, arguments)
    }

    /// Sets the value of `id` back to its base, or deletes it when it never synced, and returns whether it changed.
    private func revert(_ id: Row.ID, in connection: borrowing Connection) throws(Error) -> Bool {
        let key = id.text
        guard let stored = try connection.stored(key), stored.revert != nil else { return false }
        guard let synced = stored.synced else {
            log("unreadable local changes, not reverted", for: id)
            return false
        }
        if synced == .null {
            try connection.delete(key)
        } else {
            try connection.update(key, value: synced.storedText, revert: nil)
        }
        return true
    }

    /// The SQL condition, and its arguments, that match every value in `zone`.
    private static func condition(for zone: Server.Zone) -> (String, [(any Sendable)?]) {
        let json = JSONRepresentation(identifier: zone)
        return json == .null ? ("id -> '$.zone' IS NULL", []) : ("id -> '$.zone' = json(?)", [json.text])
    }

    /// `ids` as one JSON array of their stored text, for SQLite's `json_each`.
    private static func list(_ ids: some Collection<Row.ID>) -> String {
        JSONRepresentation(identifier: ids.map(\.text)).text
    }

    /// Removes every value in `zone`, including changes not sent yet, for `author`.
    func removeValues(in zone: Server.Zone, by author: String?) throws(Error) {
        let (condition, arguments) = Self.condition(for: zone)
        try write(by: author) { (connection, ids) throws(Error) in
            try delete(where: condition, arguments, in: connection, changing: &ids)
        }
    }

    /// Saves rows from the app in one transaction: a row with JSON saves its value, and one without removes it.
    func apply(_ rows: [Row]) throws(Error) {
        try apply(rows.map(Batch.Change.row))
    }

    /// Applies the app's changes, in order, in one transaction.
    func apply(_ changes: [Batch.Change]) throws(Error) {
        guard !changes.isEmpty else { return }
        try write(by: nil) { (connection, ids) throws(Error) in
            for change in changes {
                switch change {
                case .row(let row):
                    if let json = row.json {
                        try store(row, json: json, in: connection)
                    } else {
                        try remove(row, in: connection)
                        try removeReferences(to: row.id, in: connection, changing: &ids)
                    }
                    ids.insert(row.id)
                case .setting(let row, let key, let target):
                    guard try connection.stored(target.text)?.value != nil else {
                        throw DatabaseError(code: SQLITE_CONSTRAINT, message: "\(target.text) is not stored, so nothing can reference it.")
                    }
                    guard let json = row.json else { continue }
                    try store(row, json: json, in: connection, setting: (key: key, id: target.id))
                    ids.insert(row.id)
                case .clearing(let holder, let key, let target):
                    guard let stored = try connection.stored(holder.text), let current = stored.current, current[key] == target.id else { continue }
                    try connection.update(holder.text, setting: key, to: nil, from: stored, current: current)
                    ids.insert(holder)
                }
            }
        }
    }

    /// Applies a server's operations, in order, in one transaction, and returns each row it could not rebase.
    func apply(_ operations: [Session.Operation]) throws(Error) -> [Row] {
        guard !operations.isEmpty else { return [] }
        let favoring = mergeStrategy
        return try write(by: serverAuthor) { (connection, ids) throws(Error) in
            var unrebased: [Row] = []
            for operation in operations {
                switch operation {
                case .merge(let row):
                    if let json = row.json {
                        try merge(row, json: json, favoring: favoring, in: connection)
                    } else if try removeFromServer(row.id, in: connection) {
                        try removeReferences(to: row.id, in: connection, changing: &ids)
                    }
                    ids.insert(row.id)
                case .rebase(let row):
                    if try !rebase(row, in: connection, changing: &ids) { unrebased.append(row) }
                case .revert(let id):
                    if try revert(id, in: connection) { ids.insert(id) }
                case .delete(let id):
                    if try removeFromServer(id, in: connection) {
                        try removeReferences(to: id, in: connection, changing: &ids)
                    }
                    ids.insert(id)
                case .rebaseZone(let zone):
                    let (condition, arguments) = Self.condition(for: zone)
                    try rebase(where: condition, arguments, in: connection, changing: &ids)
                case .deleteZone(let zone):
                    let (condition, arguments) = Self.condition(for: zone)
                    try delete(where: condition, arguments, in: connection, changing: &ids)
                case .rebaseAll:
                    try rebase(where: "1", [], in: connection, changing: &ids)
                case .deleteAll:
                    try delete(where: "1", [], in: connection, changing: &ids)
                    try connection.execute("DELETE FROM sync")
                case .error(let error, let id):
                    try connection.update(id.text, error: error)
                case .token(let token, let key):
                    guard let token else {
                        try connection.execute("DELETE FROM sync WHERE name = ?", [key])
                        continue
                    }
                    guard let text = try? JSONRepresentation(token).text else {
                        log("token \(key) cannot be encoded, not saved")
                        continue
                    }
                    try connection.execute("INSERT OR REPLACE INTO sync (name, value) VALUES (?, ?)", [key, text])
                }
            }
            return unrebased
        }
    }

    /// Merges each of `rows` from the server, as a batch's `merge(row:)` does, in one transaction.
    func save(server rows: [Row]) throws(Error) {
        _ = try apply(rows.map { .merge($0) })
    }

    /// Stores an app value, pending against the last synced value, and keeps the tag.
    ///
    /// The stored references stay, except the one `setting` names, which takes the given id.
    private func store(_ row: Row, json: Data, in connection: borrowing Connection, setting reference: (key: String, id: JSONRepresentation)? = nil) throws(Error) {
        guard var value = JSONRepresentation(object: json) else { return log("not a JSON object, ignored", for: row.id) }
        value = adoptingAssets(in: value, type: row.id.type)
        let key = row.id.text
        var synced = JSONRepresentation.null
        let stored = try connection.stored(key)
        if let keys = referenceKeys[row.id.type] {
            // Only the database sets references, so the app's value keeps the stored ones.
            value = value.replacing(keys, from: stored?.current)
        }
        if let reference {
            value = value.replacing([reference.key], from: .object([(key: reference.key, value: reference.id)]))
        }
        if let stored {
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
    /// created locally since, such as after our own removal came back, has nothing on the server to remove. Returns
    /// whether it removed the value.
    private func removeFromServer(_ id: Row.ID, in connection: borrowing Connection) throws(Error) -> Bool {
        let key = id.text
        if let stored = try connection.stored(key), stored.value != nil, stored.revert != nil, stored.synced == .null {
            return false
        }
        try connection.delete(key)
        return true
    }

    /// Applies each reference's action now that `target` is removed, adding every value it changes to `ids`.
    ///
    /// Only values in the target's own zone can reference it. With `.nullify`, a reference is cleared, or the target
    /// leaves a list, as a local change to send. With `.deleteSelf`, the value holding the reference is removed as
    /// the app removes a value, and the values referencing it in turn, as far as the chain goes.
    private func removeReferences(to target: Row.ID, in connection: borrowing Connection, changing ids: inout Set<Row.ID>) throws(Error) {
        var removed = [target]
        var seen: Set<Row.ID> = [target]
        while let target = removed.popLast() {
            let (zone, zoneArguments) = Self.condition(for: target.zone)
            for referrer in referrers[target.type] ?? [] {
                let arguments: [(any Sendable)?] = [referrer.type, "$.\"\(referrer.key)\""] + zoneArguments
                let candidates = try connection.execute(
                    #"SELECT id FROM "values" WHERE id ->> '$.type' = ? AND value -> ? IS NOT NULL AND "# + zone, arguments
                )
                for columns in candidates {
                    guard let key = columns[0], let holder = Row.ID(text: key), let stored = try connection.stored(key),
                          let current = stored.current, let field = current[referrer.key]
                    else { continue }
                    let remaining: JSONRepresentation?
                    switch field {
                    case target.id:
                        remaining = nil
                    case .array(let elements) where elements.contains(target.id):
                        let kept = elements.filter { $0 != target.id }
                        remaining = kept.isEmpty ? nil : .array(kept)
                    default:
                        continue
                    }
                    if referrer.deletesSelf {
                        try remove(Row(id: holder, json: nil, tag: nil), in: connection)
                        if seen.insert(holder).inserted { removed.append(holder) }
                    } else {
                        try connection.update(key, setting: referrer.key, to: remaining, from: stored, current: current)
                    }
                    ids.insert(holder)
                }
            }
        }
    }

    /// Merges a server value with any unsynced local changes and stores the server's tag.
    ///
    /// A value the registered type cannot read, with a declared key of another type or missing, is usually a newer
    /// or older version's. It replaces local changes instead of merging, so this app never uploads its own shape
    /// over it. Keys the type does not declare never make a value unreadable, so they still merge.
    private func merge(_ row: Row, json: Data, favoring: KeepMerge<JSONRepresentation>, in connection: borrowing Connection) throws(Error) {
        let key = row.id.text
        guard let theirs = JSONRepresentation(object: json).map({ adoptingAssets(in: $0, type: row.id.type) }) else {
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
                // Assets merge by their files, so each side names its file by URL, and a merged file is adopted.
                let type = row.id.type
                let resolved = (ours: resolvingAssets(in: ours, type: type), theirs: resolvingAssets(in: theirs, type: type))
                let merged = (try? base == .null
                    ? strategy.merge(ours: resolved.ours, theirs: resolved.theirs)
                    : strategy.merge(base: resolvingAssets(in: base, type: type), ours: resolved.ours, theirs: resolved.theirs))
                    .map { adoptingAssets(in: $0, type: type) } ?? ours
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
    func fetch(pending ids: some Collection<Row.ID>) throws(Error) -> [Row] {
        guard !ids.isEmpty else { return [] }
        return try rows(where: "revert IS NOT NULL AND id IN (SELECT value FROM json_each(?))", [Self.list(ids)])
    }

    /// The stored row for `id`, or `nil` when there is none.
    func fetch(id: Row.ID) throws(Error) -> Row? {
        try rows(where: "id = ?", [id.text]).first
    }

    /// Each stored row matching `condition`, in identifier order, with its stored tag and revert difference.
    private func rows(where condition: String, _ arguments: [(any Sendable)?] = []) throws(Error) -> [Row] {
        let rows = try execute(#"""
            SELECT id, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END, value,
                CASE WHEN error IS NULL THEN NULL ELSE hex(error) END, revert
            FROM "values" WHERE \#(condition) ORDER BY id
            """#, arguments)
        return rows.compactMap { columns -> Row? in
            guard let key = columns[0] else { return nil }
            guard let id = Row.ID(text: key) else {
                log("\(key) unreadable identifier, left out")
                return nil
            }
            var row = Row(id: id, json: columns[2].map { resolvingAssets(in: Data($0.utf8), type: id.type) }, tag: columns[1].flatMap(Data.init(hex:)), error: columns[3].flatMap(Data.init(hex:)))
            row.revert = columns[4].flatMap(JSONDifference.init(text:))
            return row
        }
    }

    /// Moves the base of `row`'s value to its JSON, or to nothing without JSON, and its tag to `row`'s, leaving the
    /// value as it is, and returns whether it could. A value that changes, such as an unreadable one replaced, is
    /// added to `ids`.
    ///
    /// Whatever the value holds beyond the new base, such as an edit the app made while the upload was in flight,
    /// stays pending against it, so it is sent next and never merged twice.
    private func rebase(_ row: Row, in connection: borrowing Connection, changing ids: inout Set<Row.ID>) throws(Error) -> Bool {
        let key = row.id.text
        // The new base: the JSON, or nothing.
        let base: JSONRepresentation
        if let json = row.json {
            guard let value = JSONRepresentation(object: json) else {
                log("JSON is not an object, not rebased", for: row.id)
                return false
            }
            base = adoptingAssets(in: value, type: row.id.type)
        } else {
            base = .null
        }
        guard let stored = try connection.stored(key) else {
            // A value removed here before the server had it: the server's copy must be removed next.
            if base != .null { try connection.replace(key, tag: row.tag, value: nil, revert: base.difference(from: .null).text) }
            return true
        }
        guard let current = stored.current else {
            log("unreadable stored value replaced by the new base", for: row.id)
            if base == .null {
                try connection.delete(key)
            } else {
                try connection.replace(key, tag: row.tag, value: base.storedText, revert: nil)
            }
            ids.insert(row.id)
            return true
        }
        if current == base {
            // In sync: a removal on both sides leaves nothing behind.
            if base == .null {
                try connection.delete(key)
            } else {
                try connection.replace(key, tag: row.tag, value: stored.value, revert: nil)
            }
            return true
        }
        // Pending against the new base. With no base, the server has no record, so no tag applies.
        try connection.replace(key, tag: base == .null ? nil : row.tag, value: stored.value, revert: base.difference(from: current).text)
        return true
    }

    /// Reports a problem with one value, in the form `{"id":"42","type":"Item"} message`.
    func log(_ message: String, for id: Row.ID) {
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
        self.init(id: ID(type: String(describing: T.self), id: value.id, zone: zone), json: json, tag: nil)
    }

    /// A row from the app that removes the value of `type` with `id` from `zone`.
    init<T: Identifiable>(removing type: T.Type, id: T.ID, zone: Server.Zone) where T.ID: Codable & Sendable {
        self.init(id: ID(type: String(describing: type), id: id, zone: zone), json: nil, tag: nil)
    }
}

extension Database where Server.Zone: ExpressibleByNilLiteral {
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

    /// Saves `value` in the default zone with its `@Reference` at `keyPath` pointing at `reference`.
    public func save<T: Codable & Identifiable, Target: Identifiable>(_ value: T, to reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(Error)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try save(value, to: reference, at: keyPath, in: nil)
    }

    /// Removes the `@Reference` at `keyPath` from the stored `value` in the default zone when it points at `reference`.
    public func remove<T: Codable & Identifiable, Target: Identifiable>(_ value: T, from reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(Error)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try remove(value, from: reference, at: keyPath, in: nil)
    }
}

extension Database.Batch where Server.Zone: ExpressibleByNilLiteral {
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

    /// Saves `value` in the default zone with its `@Reference` at `keyPath` pointing at `reference`.
    public mutating func save<T: Codable & Identifiable, Target: Identifiable>(_ value: T, to reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(DatabaseError)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try save(value, to: reference, at: keyPath, in: nil)
    }

    /// Removes the `@Reference` at `keyPath` from the stored `value` in the default zone when it points at `reference`.
    public mutating func remove<T: Codable & Identifiable, Target: Identifiable>(_ value: T, from reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(DatabaseError)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try remove(value, from: reference, at: keyPath, in: nil)
    }
}

extension Database where Server.Zone == DefaultZone {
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

    /// Saves `value` in the default zone with its `@Reference` at `keyPath` pointing at `reference`.
    public func save<T: Codable & Identifiable, Target: Identifiable>(_ value: T, to reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(Error)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try save(value, to: reference, at: keyPath, in: .default)
    }

    /// Removes the `@Reference` at `keyPath` from the stored `value` in the default zone when it points at `reference`.
    public func remove<T: Codable & Identifiable, Target: Identifiable>(_ value: T, from reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(Error)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try remove(value, from: reference, at: keyPath, in: .default)
    }
}

extension Database.Batch where Server.Zone == DefaultZone {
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

    /// Saves `value` in the default zone with its `@Reference` at `keyPath` pointing at `reference`.
    public mutating func save<T: Codable & Identifiable, Target: Identifiable>(_ value: T, to reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(DatabaseError)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try save(value, to: reference, at: keyPath, in: .default)
    }

    /// Removes the `@Reference` at `keyPath` from the stored `value` in the default zone when it points at `reference`.
    public mutating func remove<T: Codable & Identifiable, Target: Identifiable>(_ value: T, from reference: Target, at keyPath: KeyPath<T, Target.ID?>) throws(DatabaseError)
    where T.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try remove(value, from: reference, at: keyPath, in: .default)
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

    /// Stores `value` and `revert`, keeping any stored tag and clearing any error.
    func update(_ key: String, value: String?, revert: String?) throws(DatabaseError) {
        try execute(#"""
            INSERT INTO "values" (id, value, revert) VALUES (?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET value = excluded.value, revert = excluded.revert, error = NULL
            """#, [key, value, revert])
    }

    /// Stores `tag`, keeping any stored value and revert and clearing any error.
    /// Stores the value whose id is `key` with its `property` set to `field`, or left out when `nil`, as a local
    /// change measured from its last synced value.
    func update(_ key: String, setting property: String, to field: JSONRepresentation?, from stored: Stored, current: JSONRepresentation) throws(DatabaseError) {
        guard case .object(var object) = current else { return }
        object.removeAll { $0.key == property }
        if let field { object.append((key: property, value: field)) }
        let value = JSONRepresentation.object(object)
        try update(key, value: value.storedText, revert: (stored.synced ?? current).difference(from: value).text)
    }

    func update(_ key: String, tag: Data?) throws(DatabaseError) {
        try execute(#"""
            INSERT INTO "values" (id, tag) VALUES (?, ?)
            ON CONFLICT (id) DO UPDATE SET tag = excluded.tag, error = NULL
            """#, [key, tag])
    }

    /// Stores `error` in an existing row, changing nothing else.
    func update(_ key: String, error: Data?) throws(DatabaseError) {
        try execute(#"UPDATE "values" SET error = ? WHERE id = ?"#, [error, key])
    }

    /// Stores `tag`, `value` and `revert`, clearing any error.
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

    /// The text stored for this value, with every object's keys sorted so equal values store the same text on every
    /// device: `NULL` for a deletion.
    var storedText: String? { self == .null ? nil : sortingKeys.description }

    /// This value with every object's keys sorted, at every depth.
    var sortingKeys: JSONRepresentation {
        switch self {
        case .array(let elements): .array(elements.map(\.sortingKeys))
        case .object(let object): .object(object.map { (key: $0.key, value: $0.value.sortingKeys) }.sorted { $0.key < $1.key })
        default: self
        }
    }

    /// This object with each top-level key of `stored` that `schema` does not declare and this object lacks.
    ///
    /// With no object schema, every key is declared, so nothing is kept.
    func keeping(_ stored: JSONRepresentation, outside schema: JSONSchema?) -> JSONRepresentation {
        guard case .object(var object) = self, case .object(let old) = stored, case .object(let properties, _)? = schema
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

extension Database {
    /// A property that references another type: the type holding it, its key, and whether the holder is removed with
    /// its target.
    typealias Referrer = (type: String, key: String, deletesSelf: Bool)
}

extension [String: JSONSchema] {
    /// The JSON key of the top-level `@Reference` to `target` that `keyPath` reads, found by reading it on a
    /// placeholder whose every id is unique.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when `T` is not registered or `keyPath` is not such a reference.
    func referenceKey<T: Decodable, Target: Identifiable>(_ keyPath: KeyPath<T, Target.ID?>, to target: Target.Type) throws(DatabaseError) -> String where Target.ID: Codable {
        let marker = JSONAnnotation.keyword("reference", values: [String(describing: Target.self)])
        guard let recorded = try? JSONSchema.placeholder(for: T.self), let id = recorded.value[keyPath: keyPath],
              let json = try? JSONRepresentation(id), let path = recorded.scalars[json], path.count == 1,
              case .key(let key) = path[0], case .object(let properties, _)? = self[String(describing: T.self)],
              properties.contains(where: { $0.key == key && $0.value.annotations.contains(marker) })
        else {
            throw DatabaseError(code: SQLITE_MISUSE, message: "The key path is not a registered \(T.self)'s @Reference to \(Target.self).")
        }
        return key
    }
}

extension [String: JSONSchema] {
    /// Every property that references each type, keyed by the target's type name.
    func referrers() -> [String: [(type: String, key: String, deletesSelf: Bool)]] {
        var referrers: [String: [(type: String, key: String, deletesSelf: Bool)]] = [:]
        for (type, schema) in self {
            guard case .object(let properties, _) = schema else { continue }
            for (key, property) in properties {
                let deletesSelf = property.annotations.contains(.keyword("delete-self"))
                for case .keyword(let name, let targets) in property.annotations where name == "reference" {
                    for target in targets { referrers[target, default: []].append((type: type, key: key, deletesSelf: deletesSelf)) }
                }
            }
        }
        return referrers
    }
}

private extension JSONRepresentation {
    /// This object with each of `keys` taken from `other` instead, and left out where `other` has none.
    func replacing(_ keys: Set<String>, from other: JSONRepresentation?) -> JSONRepresentation {
        guard case .object(var object) = self else { return self }
        object.removeAll { keys.contains($0.key) }
        if case .object(let old)? = other { object += old.filter { keys.contains($0.key) } }
        return .object(object)
    }
}
