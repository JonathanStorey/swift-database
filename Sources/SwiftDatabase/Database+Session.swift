import Foundation
public import Versioning

extension Database {
    /// What a server sees of the database while it syncs. The app never gets one.
    ///
    /// Each method is the database's own, under the same name. A server may keep its session, such as to save
    /// changes a sync engine delivers between syncs. It does not keep the database alive: once the database is
    /// released, each method throws `DatabaseError.closed`.
    public struct Session: Sendable {
        weak var database: Database?

        /// The schema of each registered type as `schema(for:)` described it, keyed by type name, such as `"Note"`, or
        /// none once closed.
        public var schemas: [String: Server.Schema] { database?.serverSchemas ?? [:] }

        /// Each `@Reference` and `@References` property paired with its other side, keyed by path, such as
        /// `"Note.tags"`: the type it points at, the property there that answers it, or `nil` for a one-sided
        /// reference, the kind of relationship, and what deleting the holder does in the app. None once closed.
        ///
        /// The app runs every rule itself and sends what it deleted, so a server needs none of its own. A server may
        /// still enforce a rule where its service does exactly the same, never one the app lacks.
        ///
        /// ```swift
        /// session.relationships["Folder.notes"]   // (target: "Note", inverse: "folder", kind: .oneToMany, deleteRule: .cascade)
        /// ```
        public var relationships: [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule)] {
            let paired: [String: Relationship.Pairing] = database?.relationships ?? [:]
            return paired.mapValues { (target: $0.target, inverse: $0.inverse, kind: $0.kind, deleteRule: $0.deleteRule) }
        }

        /// The token saved under `key`, or `nil` to fetch everything. A server with one token leaves out `key`.
        public func token(for key: String = "") throws(Error) -> Server.Token? {
            try open().token(for: key)
        }

        /// Every saved token, by key, such as to find a zone the server no longer lists.
        public func tokens() throws(Error) -> [String: Server.Token] {
            try open().tokens()
        }

        /// A snapshot of every row with a `patch`, as it is sent: one with the JSON of each pending value, and one
        /// without JSON for each local removal, each with its `tag`.
        public func pending() throws(Error) -> [Snapshot] {
            try open().pending()
        }

        /// The pending snapshot for each of `ids`, leaving out those with no `patch`.
        public func fetch(pending ids: some Collection<Snapshot.ID>) throws(Error) -> [Snapshot] {
            try open().fetch(pending: ids)
        }

        /// The stored snapshot for `id`, or `nil` when there is none. Its `json` is `nil` for a local removal.
        public func fetch(id: Snapshot.ID) throws(Error) -> Snapshot? {
            try open().fetch(id: id)
        }

        /// The snapshots of `type` in `zone` that `filter` accepts, in identifier order, leaving out local removals,
        /// such as to join a value with its references, as `CKQuery(recordType:predicate:)` finds records of one type.
        ///
        /// The type and zone are the snapshot's address, kept beside its JSON, so they are arguments rather than part
        /// of `filter`, which reads inside the JSON. The filter runs in SQLite, as the app's queries do.
        ///
        /// ```swift
        /// let note: String = noteID.text   // the id as a reference stores it
        /// let references = try session.fetch("Reference", where: .or(.comparison(["source", "id"], .equal, .string(note)),
        ///                                                            .comparison(["target", "id"], .equal, .string(note))), in: zone)
        /// ```
        ///
        /// - Throws: `DatabaseError.table` with `SQLITE_MISUSE` when part of `filter` has no SQL form.
        public func fetch(_ type: String, where filter: JSONFilter, in zone: Server.Zone) throws(Error) -> [Snapshot] {
            try open().rows(of: type, where: filter, in: zone)
        }

        /// Runs `body`, then applies every operation it made, in order, in one SQLite transaction, and returns each
        /// snapshot `rebase(snapshot:)` could not move the base to, which stays pending, such as one whose JSON is not
        /// an object. Send those again only after they change.
        ///
        /// When `body` throws, nothing is written.
        @discardableResult
        public func transaction(_ body: (inout Batch) throws(Error) -> Void) throws(Error) -> [Snapshot] {
            var batch = Batch()
            try body(&batch)
            let database = try open()
            let unrebased = try database.apply(batch.operations)
            if batch.operations.contains(where: \.deletesValues) { try database.removeUnusedAssets() }
            return unrebased
        }

        /// Calls `handler` with each committed transaction, in the order they committed, until the returned observer
        /// is released, such as to hear the app's own changes, whose `author` is `nil`.
        public func observe(_ handler: @escaping @Sendable (Transaction) -> Void) throws(Error) -> Observer {
            try open().observe(handler)
        }

        /// The database, or `DatabaseError.closed` once it was released.
        func open() throws(Error) -> Database {
            guard let database else { throw .closed }
            return database
        }
    }

    /// The token saved under `key`, or `nil` when there is none or it cannot be decoded.
    func token(for key: String = "") throws(Error) -> Server.Token? {
        guard let text = try execute("SELECT value FROM sync WHERE name = ?", [tokenName(key)]).first?.first as? String else { return nil }
        guard let token = try? JSONDecoder().decode(Server.Token.self, from: Data(text.utf8)) else {
            log("unreadable token \(key), fetching everything")
            return nil
        }
        return token
    }

    /// Every token that can be decoded, by key.
    func tokens() throws(Error) -> [String: Server.Token] {
        var tokens: [String: Server.Token] = [:]
        let prefix: String = tokenName("")
        for columns in try execute("SELECT name, value FROM sync WHERE substr(name, 1, length(?1)) = ?1", [prefix]) {
            guard let name = columns[0] as? String, let text = columns[1] as? String else { continue }
            let key = String(name.dropFirst(prefix.count))
            guard let token = try? JSONDecoder().decode(Server.Token.self, from: Data(text.utf8)) else {
                log("unreadable token \(key), fetching everything")
                continue
            }
            tokens[key] = token
        }
        return tokens
    }

    /// The name the token under `key` is saved as: the server's type name, a slash, then `key`, so a token another
    /// server saved in the same file is never read as this server's, and tells `adopt()` the file changed servers.
    func tokenName(_ key: String) -> String {
        serverAuthor + "/" + key
    }

    /// Takes over the values another server left in the file, as the database opens, so a file moves between servers,
    /// such as from `Local` to a cloud server, without losing a value.
    ///
    /// - Tokens another server saved mean its tags and synced values are its own, not this server's: they are dropped,
    ///   and every value becomes one that never synced, so this server sends them all. A removal that never reached
    ///   this server is dropped with them. `Local` saves no tokens, and its values already wait to be sent.
    /// - After such a switch, values in a zone `Zone` cannot decode, such as one shared from another account, are
    ///   deleted: they are that account's, and this server cannot reach them. Without one they are logged and kept, so
    ///   an app version whose `Zone` decodes less never deletes values as it launches.
    /// - Values without a zone move to `defaultZone` when `Zone` cannot read `null`, as a `String` cannot, keeping a
    ///   value already there.
    func adopt() throws(Error) {
        let prefix: String = tokenName("")
        try write(by: serverAuthor) { (connection, ids) throws(Error) in
            let others: String = "substr(name, 1, length(?1)) != ?1"
            let switched: Bool = try !connection.execute("SELECT 1 FROM sync WHERE \(others) LIMIT 1", [prefix]).isEmpty
            if switched {
                try connection.execute("DELETE FROM sync WHERE \(others)", [prefix])
                try rebase(where: "1", [], in: connection, changing: &ids)
            }
            for columns in try connection.execute(#"SELECT DISTINCT id -> '$.zone' FROM "values""#) {
                if let zone = columns[0] as? String {
                    guard (try? JSONDecoder().decode(Server.Zone.self, from: Data(zone.utf8))) == nil else { continue }
                    guard switched else {
                        log("values in zone \(zone) kept, \(Server.self) cannot name it")
                        continue
                    }
                    log("values in zone \(zone) deleted, \(Server.self) cannot name it")
                    try delete(where: "id -> '$.zone' = json(?)", [zone], in: connection, changing: &ids)
                } else if (try? JSONRepresentation.null.decode(Server.Zone.self)) == nil {
                    let defaultZone: JSONRepresentation = JSONRepresentation(identifier: Server.defaultZone)
                    for columns in try connection.execute(#"SELECT id FROM "values" WHERE id -> '$.zone' IS NULL"#) {
                        guard let key = columns[0] as? String, case .object(var object)? = JSONRepresentation(object: Data(key.utf8)) else { continue }
                        object.append((key: "zone", value: defaultZone))
                        // Leaves a value whose identifier is already in the default zone where it is, deleted below.
                        try connection.execute(#"UPDATE OR IGNORE "values" SET id = ? WHERE id = ?"#, [JSONRepresentation.object(object).text, key])
                    }
                    try delete(where: "id -> '$.zone' IS NULL", [], in: connection, changing: &ids)
                }
            }
        }
    }

    /// Applies a server's operations, in order, in one transaction, and returns each row it could not rebase.
    ///
    /// Then the database repairs the references, as `repairReferences(deleted:merged:)` describes, whether or not a
    /// context is open.
    func apply(_ operations: [Session.Operation]) throws(Error) -> [Snapshot] {
        guard !operations.isEmpty else { return [] }
        let (unrebased, deleted, merged) = try write(by: serverAuthor) { (connection, ids) throws(Error) in
            var unrebased: [Snapshot] = []
            // Each value, not a reference, that an operation deleted, leaving out one created here since, which stays,
            // and each reference merged. A zone or everything deleted takes its references with it.
            var deleted: [Snapshot.ID] = []
            var merged: [Snapshot.ID] = []
            let referenceType: String = String(describing: Relationship.Reference.self)
            for operation in operations {
                switch operation {
                case .merge(let row):
                    if let json = row.json {
                        try merge(row, json: json, in: connection)
                        if row.id.type == referenceType { merged.append(row.id) }
                    } else {
                        try removeFromServer(row.id, in: connection)
                        if row.id.type != referenceType, try connection.stored(row.id.text) == nil { deleted.append(row.id) }
                    }
                    ids.insert(row.id)
                case .rebase(let row):
                    if try !rebase(row, in: connection, changing: &ids) { unrebased.append(row) }
                case .revert(let id):
                    guard try revert(id, in: connection) else { continue }
                    ids.insert(id)
                    // A value that never synced is deleted rather than reverted.
                    if id.type != referenceType, try connection.stored(id.text) == nil { deleted.append(id) }
                case .delete(let id):
                    try removeFromServer(id, in: connection)
                    if id.type != referenceType, try connection.stored(id.text) == nil { deleted.append(id) }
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
                case .failure(let failure, let id):
                    var data: Data? = nil
                    if let failure {
                        guard let encoded: Data = try? JSONEncoder().encode(failure) else {
                            warn("\(id.text) failure cannot be encoded as JSON, not saved")
                            continue
                        }
                        data = encoded
                    }
                    // A change, so a view reading the value's failure hears it, only where the row held another.
                    if try connection.update(id.text, failure: data) { ids.insert(id) }
                case .token(let token, let key):
                    guard let token else {
                        try connection.execute("DELETE FROM sync WHERE name = ?", [tokenName(key)])
                        continue
                    }
                    guard let text = try? JSONRepresentation(token).text else {
                        warn("token \(key) cannot be encoded as JSON, not saved")
                        continue
                    }
                    try connection.execute("INSERT OR REPLACE INTO sync (name, value) VALUES (?, ?)", [tokenName(key), text])
                }
            }
            return (unrebased, deleted, merged)
        }
        if !deleted.isEmpty || !merged.isEmpty { try repairReferences(deleted: deleted, merged: merged) }
        return unrebased
    }

    /// Merges a server value with any unsynced local changes and stores the server's tag.
    ///
    /// A declared key this app cannot read, such as another version's change of type or a case this app does not know,
    /// keeps the server's value, so this app never uploads its own shape over it, and the rest still merges. A
    /// missing declared key is an older version's, and a key the type does not declare is a newer version's
    /// addition, so both merge as usual.
    private func merge(_ row: Snapshot, json: Data, in connection: borrowing Connection) throws(Error) {
        let key = row.id.text
        guard let theirs = JSONRepresentation(object: json).map({ adoptingAssets(in: $0, type: row.id.type) }) else {
            // The tag still matters: without the server's latest one, our next upload of this value would conflict
            // forever. A row with only a tag reads as missing.
            log("not a JSON object, kept only its tag", for: row.id)
            return try connection.update(key, tag: row.storedTag)
        }
        var incompatible: Set<String> = []
        if let schema = olderSchemas[row.id.type] {
            incompatible = schema.incompatibleKeys(in: theirs)
            if !incompatible.isEmpty { warn("\(row.id.text) kept \(incompatible.sorted()) as the server sent them, since \(row.id.type) here cannot read what another version wrote there") }
        } else {
            log("unregistered item saved", for: row.id)
        }

        var value = theirs, patch: JSONDifference? = nil, modified: Date? = row.modified
        if let stored = try connection.stored(key), stored.patch != nil {
            if stored.value == nil {
                // A local removal stands, and still reverts to the server's latest value.
                value = .null
                patch = theirs.difference(from: .null)
                modified = stored.modified
            } else if stored.current == theirs {
                // The server already has our value, usually our own upload coming back. Merging it would apply our
                // changes twice, such as a sum counting our increment again.
                modified = row.modified ?? stored.modified
            } else if var ours = stored.current, var base = stored.synced {
                // The server's keys this app cannot read are the same on every side, so they stay as it sent them.
                ours = ours.replacing(incompatible, from: theirs)
                base = base.replacing(incompatible, from: theirs)
                var strategy = merges[row.id.type] ?? DefaultMerge<JSONRepresentation>(using: nil)
                // Where both changed a key, the later modification wins, and the local change wins without both dates
                // or with equal ones, as a draft does.
                if let theirsModified = row.modified, let oursModified = stored.modified, theirsModified > oursModified {
                    strategy.favoring = .theirs
                } else {
                    strategy.favoring = .ours
                }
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
                patch = theirs.difference(from: merged)
                // A merged value still pending holds both sides' changes, so it was modified as late as either. Sent
                // with that date, it is not mistaken for an older change on a third device.
                if patch != nil { modified = [stored.modified, row.modified].compactMap(\.self).max() }
            } else {
                log("unreadable local changes, kept server", for: row.id)
            }
        }
        try connection.replace(key, tag: row.storedTag, value: value.storedText, patch: patch?.text, modified: modified)
    }

    /// Every change the server has not confirmed, as it is sent: a row with the JSON of each pending value, and
    /// one without JSON for each local removal, with its stored tag.
    func pending() throws(Error) -> [Snapshot] {
        try rows(where: "patch IS NOT NULL")
    }

    /// The change for each of `ids` the server has not confirmed, leaving out those with none.
    func fetch(pending ids: some Collection<Snapshot.ID>) throws(Error) -> [Snapshot] {
        guard !ids.isEmpty else { return [] }
        return try rows(where: "patch IS NOT NULL AND id IN (SELECT value FROM json_each(?))", [Self.list(ids)])
    }

    /// The stored row for `id`, or `nil` when there is none.
    func fetch(id: Snapshot.ID) throws(Error) -> Snapshot? {
        try rows(where: "id = ?", [id.text]).first
    }

    /// Each stored row matching `condition`, in identifier order, with its stored tag and patch.
    func rows(where condition: String, _ arguments: [(any Sendable)?] = []) throws(Error) -> [Snapshot] {
        let rows = try execute(#"SELECT id, value, tag, error, patch, modified FROM "values" WHERE \#(condition) ORDER BY id"#, arguments)
        return rows.compactMap { columns -> Snapshot? in
            guard let key = columns[0] as? String else { return nil }
            guard let id = Snapshot.ID(text: key) else {
                log("\(key) unreadable identifier, left out")
                return nil
            }
            let json: Data? = (columns[1] as? String).map { resolvingAssets(in: Data($0.utf8), type: id.type) }
            let failure: Server.Failure? = (columns[3] as? Data).flatMap { data in
                do { return try JSONDecoder().decode(Server.Failure.self, from: data) } catch {
                    log("unreadable failure, read as none: \(error)", for: id)
                    return nil
                }
            }
            let tag: Server.Tag? = (columns[2] as? Data).flatMap { data in
                do { return try JSONDecoder().decode(Server.Tag.self, from: data) } catch {
                    log("unreadable tag, read as none: \(error)", for: id)
                    return nil
                }
            }
            var row = Snapshot(id: id, json: json, tag: tag, modified: Date(stored: columns[5]), failure: failure)
            row.patch = (columns[4] as? String).flatMap(JSONDifference.init(text:))
            return row
        }
    }

    /// Moves the base of `row`'s value to its JSON, or to nothing without JSON, and its tag to `row`'s, leaving the
    /// value as it is, and returns whether it could. A value that changes, such as an unreadable one replaced, is
    /// added to `ids`.
    ///
    /// Whatever the value holds beyond the new base, such as an edit the app made while the upload was in flight,
    /// stays pending against it, so it is sent next and never merged twice.
    private func rebase(_ row: Snapshot, in connection: borrowing Connection, changing ids: inout Set<Snapshot.ID>) throws(Error) -> Bool {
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
            if base != .null { try connection.replace(key, tag: row.storedTag, value: nil, patch: base.difference(from: .null).text, modified: row.modified) }
            return true
        }
        guard let current = stored.current else {
            log("unreadable stored value replaced by the new base", for: row.id)
            if base == .null {
                try connection.delete(key)
            } else {
                try connection.replace(key, tag: row.storedTag, value: base.storedText, patch: nil, modified: row.modified)
            }
            ids.insert(row.id)
            return true
        }
        if current == base {
            // In sync: a removal on both sides leaves nothing behind.
            if base == .null {
                try connection.delete(key)
            } else {
                try connection.replace(key, tag: row.storedTag, value: stored.value, patch: nil, modified: stored.modified)
            }
            return true
        }
        // Pending against the new base. With no base, the server has no record, so no tag applies.
        try connection.replace(key, tag: base == .null ? nil : row.storedTag, value: stored.value, patch: base.difference(from: current).text, modified: stored.modified)
        return true
    }

    /// Moves the base of each row matching `condition` to nothing: its tag is dropped and its value is pending as
    /// new, and each local removal or unreadable value among them is deleted, since the server has nothing left for
    /// it, adding those to `ids`.
    private func rebase(where condition: String, _ arguments: [(any Sendable)?], in connection: borrowing Connection, changing ids: inout Set<Snapshot.ID>) throws(Error) {
        for columns in try connection.execute(#"SELECT id, value, modified FROM "values" WHERE "# + condition, arguments) {
            guard let key = columns[0] as? String else { continue }
            let value = columns[1] as? String
            guard let current = Stored(value: value, patch: nil).current, current != .null else {
                if value != nil { log("\(key) unreadable value removed") }
                try connection.delete(key)
                if let id = Snapshot.ID(text: key) { ids.insert(id) }
                continue
            }
            try connection.replace(key, tag: nil, value: value, patch: JSONRepresentation.null.difference(from: current).text, modified: Date(stored: columns[2]))
        }
    }

    /// Deletes each row matching `condition`, adding them to `ids`.
    private func delete(where condition: String, _ arguments: [(any Sendable)?], in connection: borrowing Connection, changing ids: inout Set<Snapshot.ID>) throws(Error) {
        ids.formUnion(try connection.execute(#"SELECT id FROM "values" WHERE "# + condition, arguments).compactMap { ($0[0] as? String).flatMap(Snapshot.ID.init(text:)) })
        try connection.execute(#"DELETE FROM "values" WHERE "# + condition, arguments)
    }

    /// Sets the value of `id` back to its base, or deletes it when it never synced, and returns whether it changed.
    private func revert(_ id: Snapshot.ID, in connection: borrowing Connection) throws(Error) -> Bool {
        let key = id.text
        guard let stored = try connection.stored(key), stored.patch != nil else { return false }
        guard let synced = stored.synced else {
            log("unreadable local changes, not reverted", for: id)
            return false
        }
        if synced == .null {
            try connection.delete(key)
        } else {
            // The base's own date is not kept, so the reverted value has none.
            try connection.update(key, value: synced.storedText, patch: nil, modified: nil)
        }
        return true
    }

    /// Removes a value the server removed, even one with unsynced changes, unless the server never had it: a value
    /// created locally since, such as after our own removal came back, has nothing on the server to remove.
    private func removeFromServer(_ id: Snapshot.ID, in connection: borrowing Connection) throws(Error) {
        let key = id.text
        if let stored = try connection.stored(key), stored.value != nil, stored.patch != nil, stored.synced == .null { return }
        try connection.delete(key)
    }

    /// `ids` as one JSON array of their stored text, for SQLite's `json_each`.
    private static func list(_ ids: some Collection<Snapshot.ID>) -> String {
        JSONRepresentation(identifier: ids.map(\.text)).text
    }
}

extension Database.Session {
    /// The writes a server makes together, applied by the session's `transaction(_:)` in one SQLite transaction, in
    /// the order they were made.
    ///
    /// Each operation is named for the columns it writes. A stored row keeps the current JSON in `value`, the
    /// difference back to the last synced JSON, its base, in `patch`, and the server's version of that base in `tag`.
    /// A row with a `patch` is pending.
    public struct Batch: Sendable {
        var operations: [Operation] = []

        /// Merges `snapshot`, which the server sent: its JSON becomes the base and its tag the `tag`, and any local
        /// changes are merged on top, which may change `value`. A snapshot without JSON is a removal, as `delete(id:)`.
        ///
        /// Each type and property that conforms to `Mergeable` settles its own conflicts, and every remaining conflict
        /// keeps the side modified later, by `snapshot.modified` and the date of the local change, or the local change
        /// when either date is missing. A local removal stands against a server edit. JSON equal to
        /// `value`, such as our own upload coming back, ends the pending change without merging. A key the registered
        /// type cannot read, such as another version's change of type, keeps the server's value, and the rest merges.
        /// JSON that is not an object is dropped, but its tag is kept.
        public mutating func merge(snapshot: Database.Snapshot) {
            operations.append(.merge(snapshot))
        }

        /// Moves the base to `snapshot`'s JSON and the `tag` to its tag, leaving `value` as it is, such as when the
        /// server accepted `snapshot` as it was sent. Whatever `value` holds beyond the new base, such as an edit made
        /// during the upload, stays pending.
        ///
        /// A snapshot without JSON or tag moves the base to nothing, as `rebase(id:)` does.
        public mutating func rebase(snapshot: Database.Snapshot) {
            operations.append(.rebase(snapshot))
        }

        /// Moves the base of the row for `id` to nothing, and its `tag` with it, leaving `value` as it is, so the value
        /// is sent again as new, such as after the server lost it. A local removal is dropped, since there is nothing
        /// left to remove.
        public mutating func rebase(id: Database.Snapshot.ID) {
            operations.append(.rebase(Database.Snapshot(id: id, json: nil, tag: nil)))
        }

        /// Sets `value` back to the base and `patch` to `NULL`, keeping the `tag`, such as after the server refused
        /// the change for good. A row that never synced is deleted.
        public mutating func revert(id: Database.Snapshot.ID) {
            operations.append(.revert(id))
        }

        /// Deletes the row the server removed, even one with pending changes, unless the server never had it, such as
        /// one created here since our own removal was sent.
        public mutating func delete(id: Database.Snapshot.ID) {
            operations.append(.delete(id))
        }

        /// Moves the base of every row in `zone` to nothing, as `rebase(id:)` does for one row, such as after the
        /// server lost the zone.
        public mutating func rebase(zone: Server.Zone) {
            operations.append(.rebaseZone(zone))
        }

        /// Deletes every row in `zone`, pending or not, such as after the server removed the zone.
        public mutating func delete(zone: Server.Zone) {
            operations.append(.deleteZone(zone))
        }

        /// Moves the base of every row to nothing, as `rebase(zone:)` does for one zone, such as after the server lost
        /// everything. Tokens are left as they are, for the server to save or delete.
        public mutating func rebaseAll() {
            operations.append(.rebaseAll)
        }

        /// Deletes every row and every token, such as after the user signed out.
        public mutating func deleteAll() {
            operations.append(.deleteAll)
        }

        /// Saves `failure` in the row for `id`, or clears it when `failure` is `nil`, leaving every other column as it
        /// is, such as after the server refused the row for a reason that retrying will not fix. Nothing is saved when
        /// there is no row.
        ///
        /// Any other write to the row clears it, such as the app saving the value again, so a server can skip a row
        /// with a failure until it changes. A view reading it with `Context.failure(of:)` refreshes.
        public mutating func save(failure: Server.Failure?, for id: Database.Snapshot.ID) {
            operations.append(.failure(failure, id: id))
        }

        /// Saves `token` under `key`, or deletes it when `token` is `nil`. A server with one token leaves out `key`.
        ///
        /// Save a page's token with the page's rows, so a fetch that stops partway resumes after the last page saved.
        public mutating func save(token: Server.Token?, for key: String = "") {
            operations.append(.token(token, key: key))
        }
    }

    /// One write in a `Batch`.
    enum Operation: Sendable {
        case merge(Database.Snapshot)
        case rebase(Database.Snapshot)
        case revert(Database.Snapshot.ID)
        case delete(Database.Snapshot.ID)
        case rebaseZone(Server.Zone)
        case deleteZone(Server.Zone)
        case rebaseAll
        case deleteAll
        case failure(Server.Failure?, id: Database.Snapshot.ID)
        case token(Server.Token?, key: String)
    }
}

private extension Database.Session.Operation {
    /// Whether this deletes a zone or everything, after which asset files no value names are removed.
    var deletesValues: Bool {
        switch self {
        case .deleteZone, .deleteAll: true
        default: false
        }
    }
}

extension Database.Snapshot {
    /// The tag as the database stores it in the value's row, as JSON, or `nil` when there is none or it cannot be
    /// encoded, which leaves the value as if it never synced.
    var storedTag: Data? {
        tag.flatMap { try? JSONEncoder().encode($0) }
    }
}
