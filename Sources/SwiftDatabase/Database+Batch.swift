public import Foundation
import Versioning

extension Database {
    /// The inserts and deletions the app makes together, which `transaction(_:)` saves in one SQLite transaction.
    ///
    /// Nothing is written until the closure returns, so a closure that throws leaves the database unchanged. Each
    /// change is kept pending until the server confirms it.
    ///
    /// ```swift
    /// try database.transaction { batch in
    ///     batch.insert(folder)
    ///     batch.insert(note)
    ///     batch.delete(old)
    /// }
    /// ```
    public struct Batch: Sendable {
        var changes: [Change] = []

        /// One change the app makes, applied in order.
        enum Change: Sendable {
            /// Inserts a row with JSON, or deletes one without.
            case row(Row)
            /// Deletes every value in a zone, as `row` deletes one.
            case zone(Server.Zone)
            /// Inserts a row the app edited from `base`, the value it read, or `nil` when it read none, or deletes one
            /// without JSON. A value saved since `base` is merged with the edit, which keeps ours where both changed a
            /// key and theirs elsewhere, and honors `Mergeable` values. A value removed since is saved again as edited.
            case editing(Row, base: JSONRepresentation?)
        }

        /// Inserts `value` in `zone`, or replaces the stored value with the same id, as an upsert.
        ///
        /// Top-level keys the registered type does not declare, such as a newer version's, are kept from the stored
        /// value, so an older app never removes them. So is each synced key the registered type cannot read, such as another
        /// version's change of type or a case this app does not know, so this app never uploads its own shape over
        /// it. The rest is saved and sent.
        ///
        /// - Precondition: `value` encodes as a JSON object.
        public mutating func insert<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes.append(.row(Row(value, zone: zone)))
        }

        /// Inserts each of `values` in `zone`.
        public mutating func insert<T: Codable & Identifiable>(_ values: [T], in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes += values.map { .row(Row($0, zone: zone)) }
        }

        /// Deletes `value` from `zone`: outright when it never synced, otherwise as a deletion to send.
        public mutating func delete<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes.append(.row(Row(removing: T.self, id: value.id, zone: zone)))
        }

        /// Deletes the value of `type` with `id` from `zone`.
        public mutating func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) where T.ID: Codable & Sendable {
            changes.append(.row(Row(removing: type, id: id, zone: zone)))
        }

        /// Deletes every value in `zone` as `delete(_:in:)` deletes one: outright when it never synced, otherwise as a
        /// deletion to send, so the deletions sync. Only the server's own method removes the zone itself.
        public mutating func delete(zone: Server.Zone) {
            changes.append(.zone(zone))
        }
    }

    /// Runs `body`, then saves every insert and deletion it made in one transaction, and returns what `body`
    /// returns. The only way the app writes.
    ///
    /// When `body` throws, nothing is saved.
    public func transaction<Result>(_ body: (inout Batch) throws -> Result) throws -> Result {
        var batch = Batch()
        let result = try body(&batch)
        try apply(batch.changes)
        return result
    }

    /// The value of `type` with `id` in `zone`, or `nil` when there is none, it was removed, or `type` cannot read
    /// it.
    ///
    /// A key an older version never wrote, such as a property added since, is filled with `false`, `0`, `""`, `[]` or
    /// `[:]`. A property type that conforms to `JSONDefaultable`, such as an enum, supplies its own default. A value
    /// whose missing key nothing fills, such as a `Date`, is fetched as missing.
    ///
    /// Each `@Reference` and `@References` property holds the value's saved links.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
        let identifier = Row.ID(type: String(describing: type), id: id, zone: zone)
        guard let text = try execute(#"SELECT value FROM "values" WHERE id = ?"#, [identifier.text]).first?.first as? String else { return nil }
        let userInfo: [CodingUserInfoKey: any Sendable] = try linkInfo(for: identifier)
        return decode(type, from: resolvingAssets(in: Data(text.utf8), type: identifier.type), id: identifier, userInfo: userInfo)
    }

    /// The value of `type` that `json` holds for `id`, decoded as `fetch` describes with `userInfo`, which fills its
    /// relationships, or `nil` when `type` cannot read it.
    func decode<T: Decodable>(_ type: T.Type, from json: Data, id: Row.ID, userInfo: [CodingUserInfoKey: any Sendable]) -> T? {
        let decoder = JSONDecoder()
        decoder.userInfo = userInfo
        do { return try decoder.decode(type, from: json, defaults: [.booleans, .numbers, .strings, .collections]) } catch {
            log("unreadable, fetched as missing", for: id)
            return nil
        }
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
                    }
                    ids.insert(row.id)
                case .editing(let row, let base):
                    var json: Data? = row.json
                    // Merged under the lock, so nothing saved between the read and this write is lost.
                    if let data = row.json, let ours = JSONRepresentation(object: data),
                       let current = try connection.stored(row.id.text)?.current, current != .null, current != base,
                       let text = merging(ours, from: base, onto: current, type: row.id.type)?.storedText {
                        json = Data(text.utf8)
                    }
                    let edited = Row(id: row.id, json: json, tag: nil)
                    if let json {
                        try store(edited, json: json, in: connection)
                    } else {
                        try remove(edited, in: connection)
                    }
                    ids.insert(row.id)
                case .zone(let zone):
                    let (condition, arguments) = Self.condition(for: zone)
                    for columns in try connection.execute(#"SELECT id FROM "values" WHERE value IS NOT NULL AND "# + condition, arguments) {
                        guard let text = columns[0] as? String, let id = Row.ID(text: text) else { continue }
                        try remove(Row(id: id, json: nil, tag: nil), in: connection)
                        ids.insert(id)
                    }
                }
            }
        }
    }

    /// `ours`, a value of `type` edited from `base`, merged onto `theirs`, what was saved since: ours wins where both
    /// changed a key, theirs is kept elsewhere, and `Mergeable` values merge. Without a base, every key either holds
    /// is merged. `nil` when they cannot merge.
    ///
    /// Assets merge by their files, as a server's merge does, and a save adopts the merged files.
    func merging(_ ours: JSONRepresentation, from base: JSONRepresentation?, onto theirs: JSONRepresentation, type: String) -> JSONRepresentation? {
        var strategy = merges[type] ?? DefaultMerge<JSONRepresentation>(using: nil)
        strategy.favoring = .ours
        let resolved = (ours: resolvingAssets(in: ours, type: type), theirs: resolvingAssets(in: theirs, type: type))
        guard let base else { return try? strategy.merge(ours: resolved.ours, theirs: resolved.theirs) }
        return try? strategy.merge(base: resolvingAssets(in: base, type: type), ours: resolved.ours, theirs: resolved.theirs)
    }

    /// Stores an app value, pending against the last synced value, and keeps the tag.
    ///
    /// Each key of the synced value that this app cannot read, such as another version's change of type or a case this
    /// app does not know, stays as it is, so this app never writes its own shape over it.
    private func store(_ row: Row, json: Data, in connection: borrowing Connection) throws(Error) {
        guard var value = JSONRepresentation(object: json) else { return log("not a JSON object, ignored", for: row.id) }
        value = adoptingAssets(in: value, type: row.id.type)
        let key = row.id.text
        var synced = JSONRepresentation.null
        let stored = try connection.stored(key)
        if let stored {
            if let base = stored.synced, let keys = olderSchemas[row.id.type]?.incompatibleKeys(in: base), !keys.isEmpty {
                log("kept \(keys.sorted()) as synced, since this app cannot read them", for: row.id)
                value = value.replacing(keys, from: base)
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
        try connection.update(key, value: value.storedText, patch: synced.difference(from: value).text)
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
            try connection.update(key, value: nil, patch: synced.difference(from: .null).text)
        }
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
    /// The value of `type` with `id` in the default zone.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) -> T? where T.ID: Codable & Sendable {
        try fetch(type, id: id, in: nil)
    }

    /// The values of `type` in the default zone that `predicate` accepts, sorted and sliced.
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = [], offset: Int = 0, limit: Int? = nil
    ) throws(Error) -> [T] where T.ID: Codable & Sendable {
        try fetch(type, where: predicate, sortBy: sortBy, offset: offset, limit: limit, in: nil)
    }

    /// How many values of `type` in the default zone `predicate` accepts.
    public func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil) throws(Error) -> Int where T.ID: Codable & Sendable {
        try count(type, where: predicate, in: nil)
    }
}

extension Database.Batch where Server.Zone: ExpressibleByNilLiteral {
    /// Inserts `value` in the default zone.
    public mutating func insert<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        insert(value, in: nil)
    }

    /// Inserts each of `values` in the default zone.
    public mutating func insert<T: Codable & Identifiable>(_ values: [T]) where T.ID: Codable & Sendable {
        insert(values, in: nil)
    }

    /// Deletes `value` from the default zone.
    public mutating func delete<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        delete(value, in: nil)
    }

    /// Deletes the value of `type` with `id` from the default zone.
    public mutating func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) where T.ID: Codable & Sendable {
        delete(type, id: id, in: nil)
    }
}

private extension JSONRepresentation {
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
