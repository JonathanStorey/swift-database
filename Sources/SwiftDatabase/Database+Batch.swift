import Foundation
import Synchronization
import Versioning

/// Each value `decode` could not read this launch, by type, zone and id, so its warning is given once.
private let unreadableValues = Mutex<Set<String>>([])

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
        /// The first value an insert could not encode, which `transaction(_:)` throws before saving anything.
        var failure: DatabaseError?

        /// One change the app makes, applied in order.
        enum Change: Sendable {
            /// Inserts a row with JSON, or deletes one without.
            case row(Snapshot)
            /// Deletes every value in a zone, as `row` deletes one.
            case zone(Zone)
            /// Inserts a row the app edited from `base`, the value it read, or `nil` when it read none, or deletes one
            /// without JSON. A value saved since `base` is merged with the edit, which keeps ours where both changed a
            /// key and theirs elsewhere, and honors `Mergeable` values. A value removed since is saved again as edited.
            case editing(Snapshot, base: JSONRepresentation?)
            /// Adds the reference from `source` to `target` through the property `name` of `source`, inserting either
            /// value when it has none saved, or removes it when `isAdded` is false. `name` is `nil` when the key path
            /// names no `@Reference` or `@References` property.
            case reference(source: Snapshot, target: Snapshot, name: String?, isAdded: Bool)
        }

        /// Inserts `value` in `zone`, or replaces the stored value with the same id, as an upsert: the last writer wins.
        /// A copy read earlier replaces whatever was saved since, so edit saved values through a context, whose
        /// `save()` merges each draft with what was saved, and insert here new or imported values.
        ///
        /// Top-level keys the registered type does not declare, such as a newer version's, are kept from the stored
        /// value, so an older app never removes them. So is each synced key the registered type cannot read, such as
        /// another version's change of type or a case this app does not know, so this app never uploads its own shape
        /// over it. The rest is saved and sent.
        ///
        /// A value JSON cannot hold, such as one with a `Double.nan` or an infinity, makes `transaction(_:)` throw
        /// `DatabaseError.invalidValue`, saving nothing.
        ///
        /// - Precondition: `T` is registered, and `value` encodes as a JSON object, unlike a type whose `encode(to:)`
        ///   writes a single value. Either mistake stops the app as the transaction applies it.
        public mutating func insert<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) where T.ID: Codable & Sendable {
            do { changes.append(.row(try Snapshot(value, zone: zone))) } catch { failure = failure ?? error }
        }

        /// Inserts each of `values` in `zone`.
        public mutating func insert<T: Codable & Identifiable>(_ values: [T], in zone: Zone = .default) where T.ID: Codable & Sendable {
            for value in values { insert(value, in: zone) }
        }

        /// Deletes `value` from `zone` with every reference touching it, following each delete rule, as a context's
        /// `delete(_:)` does: outright when it never synced, otherwise as a deletion to send.
        ///
        /// The rules run when `transaction(_:)` saves, against what is saved then, so a `.cascade` or `.deleteOrphans`
        /// reaches every target saved by that time, earlier changes in this batch included.
        public mutating func delete<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) where T.ID: Codable & Sendable {
            changes.append(.row(Snapshot(removing: T.self, id: value.id, zone: zone)))
        }

        /// Deletes the value of `type` with `id` from `zone`, as `delete(_:in:)` deletes a value.
        public mutating func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Zone = .default) where T.ID: Codable & Sendable {
            changes.append(.row(Snapshot(removing: type, id: id, zone: zone)))
        }

        /// Deletes every value in `zone`, references included, as `delete(_:in:)` deletes one: outright when it never
        /// synced, otherwise as a deletion to send, so the deletions sync. Only the server's own method removes the
        /// zone itself.
        public mutating func delete(zone: Zone) {
            changes.append(.zone(zone))
        }

        /// Inserts `snapshot` as the app writes a value, or deletes its value when it has no JSON, such as a sample
        /// `samples()` made.
        package mutating func insert(snapshot: Snapshot) {
            changes.append(.row(snapshot))
        }

        /// Stores `value` under `key` in `zone`, replacing what was stored there, as `UserDefaults.set(_:forKey:)`
        /// does and `@DataStorage` writes, apart from every value of its type a query reads.
        ///
        /// ```swift
        /// try database.transaction { $0.insert(preferences, forKey: "preferences") }
        /// ```
        ///
        /// The transaction throws `DatabaseError.schema` when `T` is not registered, and `.invalidValue` when `value`
        /// cannot be encoded.
        ///
        /// - Precondition: `value` encodes as a JSON object, unlike a type whose `encode(to:)` writes a single value.
        public mutating func insert<T: Codable>(_ value: T, forKey key: String, in zone: Zone = .default) {
            do { changes.append(.row(try Snapshot(value, forKey: key, zone: zone))) } catch { failure = failure ?? error }
        }

        /// Deletes the value of `type` stored under `key` in `zone` with every reference it holds, following each
        /// delete rule, as `UserDefaults.removeObject(forKey:)` does, so `@DataStorage` reads its default again.
        public mutating func delete<T: Codable>(_ type: T.Type, forKey key: String, in zone: Zone = .default) {
            changes.append(.row(Snapshot(removing: type, forKey: key, zone: zone)))
        }

        /// Adds `target` to the `@References` property `values` reads, in `zone`, after the others, from either
        /// side, as a context's `insert(_:into:)` does.
        ///
        /// ```swift
        /// try database.transaction { batch in
        ///     try batch.insert(note, into: folder.notes)
        ///     try batch.insert(tag, into: note.tags)
        /// }
        /// ```
        ///
        /// A model holds no references, so `note.tags` itself is always empty. It is read for which property it is, and
        /// whose, as `Relationship.Address.reported(by:)` describes.
        ///
        /// A side holding one value holds only the new one, so adding a note to a folder takes it out of its old
        /// folder. A reference already there keeps its place. A source or target with no saved value is inserted, as
        /// `insert(_:in:)` inserts it, so a new folder and a new note are related in one call.
        ///
        /// `transaction(_:)` throws `DatabaseError.schema`, saving nothing, when the property relates a value to itself.
        ///
        /// - Throws: `DatabaseError.schema` when `values` reads no `@References` property, as a plain array does, and
        ///   `.invalidValue` when the source or `target` cannot be encoded.
        public mutating func insert<Target: Codable & Identifiable>(
            _ target: Target, into values: @autoclosure () throws(DatabaseError) -> [Target], in zone: Zone = .default
        ) throws(DatabaseError) where Target.ID: Codable & Sendable {
            try reference(target, at: try Relationship.Address.reported(by: values), in: zone, isAdded: true)
        }

        /// Points the `@Reference` property `value` reads, in `zone`, at `target`, replacing what it held, as
        /// the `@References` overload adds to a list.
        public mutating func insert<Target: Codable & Identifiable>(
            _ target: Target, into value: @autoclosure () throws(DatabaseError) -> Target?, in zone: Zone = .default
        ) throws(DatabaseError) where Target.ID: Codable & Sendable {
            try reference(target, at: try Relationship.Address.reported(by: value), in: zone, isAdded: true)
        }

        /// Removes `target` from the `@References` property `values` reads, in `zone`. Both values stay, unless
        /// the property is `.deleteOrphans` and nothing holds `target` when the transaction ends.
        ///
        /// ```swift
        /// try database.transaction { batch in try batch.remove(tag, from: note.tags) }
        /// ```
        public mutating func remove<Target: Codable & Identifiable>(
            _ target: Target, from values: @autoclosure () throws(DatabaseError) -> [Target], in zone: Zone = .default
        ) throws(DatabaseError) where Target.ID: Codable & Sendable {
            try reference(target, at: try Relationship.Address.reported(by: values), in: zone, isAdded: false)
        }

        /// Removes `target` from the `@Reference` property `value` reads, in `zone`, when it holds it, as the
        /// `@References` overload does.
        public mutating func remove<Target: Codable & Identifiable>(
            _ target: Target, from value: @autoclosure () throws(DatabaseError) -> Target?, in zone: Zone = .default
        ) throws(DatabaseError) where Target.ID: Codable & Sendable {
            try reference(target, at: try Relationship.Address.reported(by: value), in: zone, isAdded: false)
        }

        /// Adds a reference to the value with `targetID` to the `@References` property at `keyPath` of the value with
        /// `sourceID` in `zone`, as `insert(_:into:at:in:)` adds one between values, for an import or a seed that has
        /// only ids:
        ///
        /// ```swift
        /// try database.transaction { batch in
        ///     for line in playlistLines { batch.insert(id: line.trackID, into: line.playlistID, at: \Playlist.tracks) }
        /// }
        /// ```
        ///
        /// Unlike the value form it inserts no value, so both values should be saved, before or in the same batch.
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, into sourceID: Source.ID, at keyPath: KeyPath<Source, [Target]>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            reference(targetID, of: Target.self, sourceID, of: Source.self, name: keyPath.relationshipEnd()?.path, in: zone, isAdded: true)
        }

        /// Points the `@Reference` property at `keyPath` of the value with `sourceID` in `zone` at the value with
        /// `targetID`, replacing what it held, inserting no value.
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, into sourceID: Source.ID, at keyPath: KeyPath<Source, Target?>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            reference(targetID, of: Target.self, sourceID, of: Source.self, name: keyPath.relationshipEnd()?.path, in: zone, isAdded: true)
        }

        /// Removes the value with `targetID` from the `@References` property at `keyPath` of the value with `sourceID`
        /// in `zone`, as `remove(_:from:at:in:)` does.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, from sourceID: Source.ID, at keyPath: KeyPath<Source, [Target]>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            reference(targetID, of: Target.self, sourceID, of: Source.self, name: keyPath.relationshipEnd()?.path, in: zone, isAdded: false)
        }

        /// Removes the value with `targetID` from the `@Reference` property at `keyPath` of the value with `sourceID`
        /// in `zone`, as `remove(_:from:at:in:)` does.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, from sourceID: Source.ID, at keyPath: KeyPath<Source, Target?>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            reference(targetID, of: Target.self, sourceID, of: Source.self, name: keyPath.relationshipEnd()?.path, in: zone, isAdded: false)
        }

        /// Adds, or without `isAdded` removes, `target` to the property at `address`, saving the source the address
        /// carries and, when adding, `target`, each inserted where the database has none of it.
        ///
        /// - Throws: `DatabaseError.invalidValue` when the source or `target` cannot be encoded.
        private mutating func reference<Target: Codable & Identifiable>(
            _ target: Target, at address: Relationship.Address, in zone: Zone, isAdded: Bool
        ) throws(DatabaseError) where Target.ID: Codable & Sendable {
            let target: Snapshot = isAdded ? try Snapshot(target, zone: zone) : Snapshot(removing: Target.self, id: target.id, zone: zone)
            changes.append(.reference(source: try Snapshot(sourceAt: address, zone: zone), target: target, name: address.source?.path, isAdded: isAdded))
        }

        /// Adds, or without `isAdded` removes, the reference from the value with `sourceID` through its property `name`
        /// to the value with `targetID`, by ids alone.
        private mutating func reference<Source: Identifiable, Target: Identifiable>(
            _ targetID: Target.ID, of target: Target.Type, _ sourceID: Source.ID, of source: Source.Type, name: String?, in zone: Zone, isAdded: Bool
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: name, isAdded: isAdded))
        }
    }

    /// Runs `body`, then saves every insert and deletion it made in one transaction, and returns what `body`
    /// returns. The only way the app writes.
    ///
    /// When `body` throws, nothing is saved, and neither is anything when an insert could not encode its value, which
    /// throws `DatabaseError.invalidValue` naming the first.
    public func transaction<Result>(_ body: (inout Batch) throws -> Result) throws -> Result {
        var batch = Batch()
        let result = try body(&batch)
        if let failure = batch.failure { throw failure }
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
    /// Each `@Reference` and `@References` property holds its address, which `fetch(note.tags)` reads.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Zone = .default) throws(Error) -> T? where T.ID: Codable & Sendable {
        try fetch(type, ids: [id], in: zone).first
    }

    /// The saved values of `type` with `ids` in `zone` that `type` reads, in the order of `ids`, read in one statement,
    /// each with its draft in `drafted` in place of what is saved, `nil` for one deleted there, as a context reads them.
    func fetch<T: Codable & Identifiable>(
        _ type: T.Type, ids: [T.ID], in zone: Zone, drafted: [Snapshot.ID: Data?] = [:]
    ) throws(Error) -> [T] where T.ID: Codable & Sendable {
        let identifiers: [Snapshot.ID] = ids.map { Snapshot.ID(type, id: $0, zone: zone) }
        let saved: [Snapshot.ID: Data] = try json(of: identifiers.filter { drafted[$0] == nil })
        return identifiers.compactMap { identifier in
            (drafted[identifier] ?? saved[identifier]).flatMap { decode(type, from: $0, id: identifier) }
        }
    }

    /// The saved JSON of each of `ids` that has a value, with its assets as files, read in one statement.
    func json(of ids: [Snapshot.ID]) throws(Error) -> [Snapshot.ID: Data] {
        guard !ids.isEmpty else { return [:] }
        let (condition, arguments) = ids.count == 1 ? Self.condition(for: ids[0]) : Self.condition(for: ids)
        // References are read as their JSON, which only the `snapshots` view builds. A list of values reads `values`
        // alone, since SQLite before 3.47 reads every row of a view to match one. A list of references reads the view,
        // once for them all.
        let table: String = ids.allSatisfy { $0.type == Relationship.Reference.typeName } ? "snapshots" : #""values""#
        var found: [Snapshot.ID: Data] = [:]
        for columns in try execute("SELECT zone, owner, type, id, value FROM \(table) WHERE value IS NOT NULL AND \(condition)", arguments) {
            guard let id = Snapshot.ID(columns: columns), let text = columns[4] as? String else { continue }
            found[id] = resolvingAssets(in: Data(text.utf8), type: id.type)
        }
        return found
    }

    /// The value stored under `key` in `zone`, or `defaultValue` when none is, as `@DataStorage` reads it and
    /// `UserDefaults` keeps a value under a key, read as `fetch(_:id:in:)` reads a value.
    ///
    /// `defaultValue` comes back as if stored there, so a context adds references to it as the stored value's.
    ///
    /// ```swift
    /// let preferences: Preferences = try database.fetch(forKey: "preferences", default: Preferences())
    /// ```
    ///
    /// - Throws: `.schema` when `T` is not registered.
    public func fetch<T: Codable>(forKey key: String, default defaultValue: T, in zone: Zone = .default) throws(Error) -> T {
        let identifier = Snapshot.ID(T.self, forKey: key, zone: zone)
        guard schemas[identifier.type] != nil else {
            throw .schema("\(T.self) is not registered, so no value of it can be stored under \"\(key)\".")
        }
        if let json: Data = try json(of: [identifier])[identifier], let value: T = decode(T.self, from: json, id: identifier) { return value }
        // Read as if stored, so its references name where it is stored.
        guard let json: Data = try? JSONEncoder().encode(defaultValue) else { return defaultValue }
        return decode(T.self, from: json, id: identifier) ?? defaultValue
    }

    /// The value of `type` that `json` holds for `id`, decoded as `fetch` describes, its `@Reference` and
    /// `@References` properties given their address, or `nil` when `type` cannot read it.
    func decode<T: Decodable>(_ type: T.Type, from json: Data, id: Snapshot.ID) -> T? {
        let decoder = JSONDecoder()
        decoder.userInfo = [.source: Relationship.Reference.Path(type: id.type, path: nil, stored: id.id), .zone: id.zone]
        do { return try decoder.decode(type, from: json, defaults: Self.defaults) } catch {
            // A value this version cannot read means a property's type changed in a way this version cannot take. Every
            // read of it fails the same way, so it is told once a launch.
            let key: String = "\(T.self) \(id.zone) \(id.text)"
            if unreadableValues.withLock({ $0.insert(key).inserted }) {
                warn("\(id.text) cannot be read as \(T.self), fetched as missing: \(error)")
            }
            return nil
        }
    }

    /// Applies the app's changes, in order, in one transaction.
    ///
    /// A deletion follows the delete rules, and a reference change finds the references it replaces, each against what
    /// is saved when it applies. A context's `editing` changes do neither, since the context already did.
    func apply(_ changes: [Batch.Change]) throws(Error) {
        guard !changes.isEmpty else { return }
        // Each value's asset files, copied in before the lock is taken.
        var values: [(type: String, json: Data)] = []
        if !assetKeys.isEmpty {
            for change in changes {
                switch change {
                case .row(let row), .editing(let row, _): if let json = row.json { values.append((row.id.type, json)) }
                case .reference(let source, let target, _, _): values += [source, target].compactMap { end in end.json.map { (end.id.type, $0) } }
                case .zone: break
                }
            }
        }
        let adopted: [String: String] = adoptedAssets(in: values)
        try write(by: nil) { (connection, ids) throws(Error) in
            // Each reference removed without deleting a value, with its zone, whose `.deleteOrphans` ends are checked once
            // every change is written.
            var released: [(reference: Relationship.Reference, zone: Zone)] = []
            let deletesOrphans: Bool = relationships.values.contains { $0.deleteRule == .deleteOrphans }
            // Each reference added by ids alone, with its ends, whose values must be saved by the end of the transaction.
            var byIDs: [(reference: Snapshot.ID, ends: [Snapshot.ID])] = []
            var index: Int = 0
            while index < changes.count {
                // A run of a context's saved deletions, such as a cascade's thousands, is removed together.
                var end: Int = index
                var removals: [(id: Snapshot.ID, base: JSONRepresentation?)] = []
                while end < changes.count, case .editing(let row, let base) = changes[end], row.json == nil {
                    removals.append((row.id, base))
                    end += 1
                }
                if !removals.isEmpty {
                    released += try remove(removals, in: connection, changing: &ids, releasing: deletesOrphans)
                    index = end
                    continue
                }
                let change: Batch.Change = changes[index]
                index += 1
                switch change {
                case .row(let row):
                    // A value of a type that is not registered has no schema to be saved by, whether stored under a key
                    // or as itself. Deleting one by id is harmless, so only a value to store is refused: under a key
                    // as `fetch(forKey:)` refuses it, and as itself as a mistake in the code, as `Context.insert` does.
                    if row.id.type.isStorageName, schemas[row.id.type] == nil {
                        throw .schema("\(row.id.type.dropFirst(String(storageOf: "").count)) is not registered, so no value of it can be stored under \(row.id.id).")
                    }
                    precondition(row.json == nil || row.id.type.isStorageName || types[row.id.type] != nil,
                                 "\(row.id.type) is not registered, so no value of it can be stored. Add it to Database(for:).")
                    guard let json = row.json else {
                        try delete(row.id, in: connection, changing: &ids)
                        continue
                    }
                    if try store(row, json: json, adopted: adopted, in: connection) { ids.insert(row.id) }
                case .reference(let source, let target, let name, let isAdded):
                    let found = try Self.reference(from: source.id, at: name, to: target.id, following: relationships)
                    let referenceID = Snapshot.ID(Relationship.Reference.self, id: found.reference.id, zone: source.id.zone)
                    guard isAdded else {
                        // Only a reference saved before lets go of its ends, so removing one never held, as a context
                        // does, leaves a `.deleteOrphans` target nothing holds yet, such as one just created.
                        let wasHeld: Bool = try connection.holds(referenceID.key)
                        try remove(referenceID, in: connection, changing: &ids)
                        if wasHeld { released.append((found.reference, source.id.zone)) }
                        continue
                    }
                    for value in [source, target] {
                        guard let json = value.json, try connection.stored(value.id.key)?.value == nil else { continue }
                        if value.id == target.id { warnOfCopy(target.id, in: connection) }
                        if try store(value, json: json, adopted: adopted, in: connection) { ids.insert(value.id) }
                    }
                    // Added already, so it keeps its timestamp and its place.
                    guard try !connection.holds(referenceID.key) else { continue }
                    // Each side holding one value lets go of the one it held, such as the note's old folder.
                    for end in found.replacing {
                        for old in try references(at: end.path, asSource: end.path == found.reference.source, in: source.id.zone, in: connection) {
                            let oldID = Snapshot.ID(Relationship.Reference.self, id: old.id, zone: source.id.zone)
                            try remove(oldID, in: connection, changing: &ids)
                            released.append((old, source.id.zone))
                        }
                    }
                    try connection.update(referenceID.key, adding: found.reference, modified: .now)
                    ids.insert(referenceID)
                    if source.json == nil || target.json == nil { byIDs.append((referenceID, [source.id, target.id])) }
                case .editing(let row, let base):
                    var json: Data? = row.json
                    // Merged under the lock, so nothing saved between the read and this write is lost.
                    if let data = row.json, let current = try connection.stored(row.id.key)?.current, current != .null, current != base,
                       let ours = JSONRepresentation(object: data),
                       let text = merging(ours, from: base, onto: current, type: row.id.type)?.storedText {
                        json = Data(text.utf8)
                    }
                    if let json {
                        if try store(Snapshot(id: row.id, json: json, tag: nil), json: json, adopted: adopted, in: connection) { ids.insert(row.id) }
                    } else {
                        released += try remove([(row.id, base)], in: connection, changing: &ids, releasing: deletesOrphans)
                    }
                case .zone(let zone):
                    let (condition, arguments) = Self.condition(for: zone)
                    for columns in try connection.execute("SELECT \(Snapshot.ID.columns) FROM snapshots WHERE value IS NOT NULL AND " + condition, arguments) {
                        guard let id = Snapshot.ID(columns: columns) else { continue }
                        try remove(id, in: connection, changing: &ids)
                    }
                }
            }

            // A reference by ids alone whose value the transaction never saved would be left out of every read and kept
            // for good, so it is deleted, and the import that wrote it hears why. Only these references are checked, so
            // the cost grows with the transaction, not the file.
            for (reference, ends) in byIDs where try connection.holds(reference.key) {
                var missing: Snapshot.ID?
                for end in ends where try connection.stored(end.key)?.value == nil { missing = end }
                guard let missing else { continue }
                warn("A reference by ids alone was not saved, since \(missing.text) was not saved in the same transaction. Insert both values in the transaction that relates them.")
                try remove(reference, in: connection, changing: &ids)
            }

            // Each value a `.deleteOrphans` property let go of by removing its reference, rather than by deleting its
            // source, is deleted, by its own rules, when nothing holds it now that every change is written. So a value
            // moved within one save, removed from one source and added to another, stays.
            var candidates: [Snapshot.ID] = []
            for (reference, zone) in released {
                for (near, far) in [(reference.source, reference.target), (reference.target, reference.source)] {
                    guard let path = near.path, relationships["\(near.type).\(path)"]?.deleteRule == .deleteOrphans else { continue }
                    let candidate = Snapshot.ID(type: far.type, stored: far.id, zone: zone)
                    if !candidates.contains(candidate) { candidates.append(candidate) }
                }
            }
            for candidate in candidates {
                guard try connection.stored(candidate.key)?.value != nil else { continue }
                // Its own one-sided references never keep it, as `deleteOrphans` describes.
                let isOrphan: Bool = try references(of: [candidate], in: connection).allSatisfy { reference in
                    let isSource: Bool = reference.source.type == candidate.type && reference.source.id == candidate.id
                    let far: Relationship.Reference.Path = isSource ? reference.target : reference.source
                    return (isSource && far.path == nil) || (far.type == candidate.type && far.id == candidate.id)
                }
                guard isOrphan else { continue }
                try delete(candidate, in: connection, changing: &ids)
            }
        }
    }

    /// Repairs what a server's changes did to the references, as the app's own change, so each repair syncs too:
    /// deletes every saved reference touching each of `deleted`, the values the server deleted, and, on each side
    /// holding one value that a reference in `merged` reaches, every reference but the newest.
    ///
    /// A server's deletion never runs delete rules, since the device that deleted the value ran them and sends what
    /// they deleted. This catches the references it could not know of, such as a tag another device added to a note
    /// while this one deleted it. Two devices that each set one note's folder leave it two references, and every
    /// device keeps the same one, the later, as the property already reads it.
    func repairReferences(deleted: [Snapshot.ID], merged: [Snapshot.ID]) throws(Error) {
        try write(by: nil) { (connection, ids) throws(Error) in
            // Each reference to remove, with its zone.
            var removed: [(reference: Relationship.Reference, zone: Zone)] = []
            for value in deleted {
                removed += try references(of: [value], in: connection).map { ($0, value.zone) }
            }
            for id in merged {
                guard let text = try connection.stored(id.key)?.value,
                      let reference = try? JSONDecoder().decode(Relationship.Reference.self, from: Data(text.utf8)) else { continue }
                for end in [reference.source, reference.target] {
                    guard let path = end.path, relationships["\(end.type).\(path)"]?.isMany == false else { continue }
                    let value = Snapshot.ID(type: end.type, stored: end.id, zone: id.zone)
                    // In the order a property reads them, so the last is the one it shows.
                    let held: [Relationship.Reference] = try references(of: [value], in: connection)
                        .filter { $0.source == end || $0.target == end }
                        .sorted { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }
                    removed += held.dropLast().map { ($0, id.zone) }
                }
            }
            for (reference, zone) in removed {
                let id = Snapshot.ID(Relationship.Reference.self, id: reference.id, zone: zone)
                try remove(id, in: connection, changing: &ids)
            }
        }
    }

    /// Warns, in a debug build, that relating saves the target `id` as new in the source's zone while another zone
    /// holds a value with its id, such as a tag fetched from `Zone.default` added to a note in `"Work"`. References never
    /// cross zones, so the two copies then change apart.
    func warnOfCopy(_ id: Snapshot.ID, in connection: borrowing Connection) {
        #if DEBUG
        let sql: String = #"SELECT zone, owner FROM "values" WHERE type = ? AND id = ? AND value IS NOT NULL AND (zone, owner) != (?, ?) LIMIT 1"#
        guard let row = (try? connection.execute(sql, [id.type, id.id, id.zone.name, id.zone.owner ?? ""]))?.first,
              let other = row[0] as? String else { return }
        warn("""
            Relating saves \(id.text) as a new value in zone \(id.zone.name), since references never cross zones, while \
            zone \(other) holds a \(id.type) with that id. The two then change apart. Fetch the target from the source's \
            zone, or copy it there on purpose with insert(_:in:).
            """)
        #endif
    }

    /// Deletes every saved reference whose source or target has no saved value, as the app's own change, so the
    /// deletions sync too.
    ///
    /// `sync()` runs it once the server's fetch has returned, when everything the server sent is saved, since a
    /// reference may arrive before its value. It catches a reference that outlived its value, such as a tag another
    /// device added to a note after this device deleted it.
    func deleteDanglingReferences() throws(Error) {
        try write(by: nil) { (connection, ids) throws(Error) in
            // Every reference one of whose values is not saved, found in one statement.
            let missing: (String) -> String = { end in
                #"NOT EXISTS (SELECT 1 FROM "values" AS v WHERE v.zone = r.zone AND v.owner = r.owner AND v.type = r.\#(end)_type AND v.id = r.\#(end)_id AND v.value IS NOT NULL)"#
            }
            let sql: String = #"SELECT r.zone, r.owner, 'Reference', r.id FROM "references" AS r WHERE r.timestamp IS NOT NULL AND ("# + missing("source") + " OR " + missing("target") + ")"
            for columns in try connection.execute(sql) {
                guard let id = Snapshot.ID(columns: columns) else { continue }
                try remove(id, in: connection, changing: &ids)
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

    /// Every value deleting `ids` deletes, starting with `ids`, and every reference touching one of them, by the delete
    /// rules in `relationships`, reading the references of many values at once through `references`.
    ///
    /// Every reference of a deleted value goes, which is all `.nullify` does. `.cascade` deletes each target.
    /// `.deleteOrphans` deletes each target that no reference outside the deletion still touches, checked again
    /// whenever the deletion grows, so a target that only another deleted target held goes too. A value's own one-sided
    /// references never keep it, and neither does a reference to itself. Each value deleted follows its own rules.
    ///
    /// The walk goes a level at a time: the values `ids` reach first, then the values those reach, and so on, reading
    /// the references of each level, and of each round of `.deleteOrphans` candidates, in one call, so a cascade of
    /// ten thousand values or a predicate matching as many reads a handful of statements rather than one per value.
    ///
    /// A context reads its drafts over what is saved, and a batch reads what is saved as it applies, so both delete
    /// the same values.
    static func deletion(
        of ids: [Snapshot.ID], following relationships: [String: Relationship.Pairing],
        references: ([Snapshot.ID]) throws(Error) -> [Relationship.Reference]
    ) throws(Error) -> (values: [Snapshot.ID], references: [Relationship.Reference]) {
        /// The end of `reference` holding `value`, then the other end, and the value at the other end.
        func ends(of reference: Relationship.Reference, from value: Snapshot.ID) -> (near: Relationship.Reference.Path, far: Relationship.Reference.Path, other: Snapshot.ID?) {
            let isSource: Bool = reference.source.type == value.type && reference.source.id == value.id
            let (near, far) = isSource ? (reference.source, reference.target) : (reference.target, reference.source)
            return (near, far, Snapshot.ID(type: far.type, stored: far.id, zone: value.zone))
        }

        // Each value to delete, in the order the rules reach it, and the same as a set, and every reference touching
        // one, by id.
        var values: [Snapshot.ID] = []
        var deleted: Set<Snapshot.ID> = []
        for id in ids where deleted.insert(id).inserted { values.append(id) }
        var found: [UUID: Relationship.Reference] = [:]
        // Each `.deleteOrphans` target, in the order it was reached, and the same as a set.
        var candidates: [Snapshot.ID] = []
        var reached: Set<Snapshot.ID> = []
        // The references touching each value, read once, since a candidate may be checked again and then walked.
        var read: [Snapshot.ID: [Relationship.Reference]] = [:]
        /// Reads, in one call, the references touching each of `wanted` not read yet, each filed under every end it
        /// touches among them.
        func readReferences(of wanted: [Snapshot.ID]) throws(Error) {
            var unread: [Snapshot.ID] = []
            for value in wanted where read[value] == nil {
                read[value] = []
                unread.append(value)
            }
            guard !unread.isEmpty else { return }
            // Each value as a reference's end names it, by its type and its id's text, since an end carries no zone.
            let byEnd: [[String]: [Snapshot.ID]] = Dictionary(grouping: unread) { [$0.type, $0.id] }
            for reference in try references(unread) {
                // A reference to its own source is filed once.
                let touched: Set<Snapshot.ID> = Set([reference.source, reference.target].flatMap { byEnd[[$0.type, $0.id]] ?? [] })
                for value in touched { read[value, default: []].append(reference) }
            }
        }
        var walked: Int = 0
        while walked < values.count {
            while walked < values.count {
                let level: [Snapshot.ID] = Array(values[walked...])
                walked = values.count
                try readReferences(of: level)
                for current in level {
                    for reference in read[current] ?? [] {
                        found[reference.id] = reference
                        let (near, _, other) = ends(of: reference, from: current)
                        // A one-sided reference's target has no property, so its side only nullifies.
                        let rule: Relationship.DeleteRule = near.path.flatMap { relationships["\(near.type).\($0)"]?.deleteRule } ?? .nullify
                        guard let other, rule != .nullify else { continue }
                        if rule == .cascade {
                            if deleted.insert(other).inserted { values.append(other) }
                        } else if reached.insert(other).inserted {
                            candidates.append(other)
                        }
                    }
                }
            }
            // Each candidate nothing outside the deletion refers to joins it, and is walked in turn.
            let open: [Snapshot.ID] = candidates.filter { !deleted.contains($0) }
            try readReferences(of: open)
            for candidate in open {
                let isOrphan: Bool = (read[candidate] ?? []).allSatisfy { reference in
                    let (near, far, other) = ends(of: reference, from: candidate)
                    let isOwnOneSided: Bool = near == reference.source && far.path == nil
                    return isOwnOneSided || other == candidate || other.map(deleted.contains) == true
                }
                if isOrphan {
                    deleted.insert(candidate)
                    values.append(candidate)
                }
            }
        }
        return (values, Array(found.values))
    }

    /// The reference adding the value `target` to the property `name` of the value `source`, written from the side
    /// without `from:`, and each end whose property holds one value, with the value there, where the reference replaces
    /// whatever other reference that end held.
    ///
    /// - Throws: `DatabaseError.schema` when `name` is not a `@Reference` or `@References` property of the source's
    ///   type pointing at the target's type, or the reference would relate a value to itself through one property.
    static func reference(
        from source: Snapshot.ID, at name: String?, to target: Snapshot.ID, following relationships: [String: Relationship.Pairing]
    ) throws(Error) -> (reference: Relationship.Reference, replacing: [(path: Relationship.Reference.Path, value: Snapshot.ID)]) {
        guard let name, let relationship = relationships["\(source.type).\(name)"], relationship.target == target.type else {
            throw .schema("\(source.type).\(name ?? "?") is not a @Reference or @References property pointing at \(target.type).")
        }
        let near = Relationship.Reference.Path(type: source.type, path: name, stored: source.id)
        let far = Relationship.Reference.Path(type: target.type, path: relationship.inverse, stored: target.id)
        guard near != far else {
            throw .schema("\(near.name) cannot relate a value to itself.")
        }
        // A one-sided reference's target has no property, so it holds any number.
        let targetHoldsOne: Bool = relationship.inverse.flatMap { relationships["\(target.type).\($0)"]?.isMany } == false
        return (
            reference: relationship.isSource ? Relationship.Reference(source: near, target: far) : Relationship.Reference(source: far, target: near),
            replacing: (relationship.isMany ? [] : [(near, source)]) + (targetHoldsOne ? [(far, target)] : [])
        )
    }

    /// Stores an app value, pending against the last synced value, and keeps the tag.
    ///
    /// Each key of the synced value that this app cannot read, such as another version's change of type or a case this
    /// app does not know, stays as it is, so this app never writes its own shape over it.
    ///
    /// A value new to this file, of a type without assets, has nothing to keep, merge or adopt, so its JSON is stored as
    /// it came: `Snapshot(_:zone:)` and a context's save write the text `storedText` would, and building a tree only to
    /// write that text again made storing new values more than twice as slow.
    ///
    /// A value stored as it already is, compared by its canonical text, writes nothing, so `modified` stays and no
    /// observer hears it. Returns whether the row changed. Its asset files take the names `adopted` found before the
    /// lock.
    private func store(_ row: Snapshot, json: Data, adopted: [String: String], in connection: borrowing Connection) throws(Error) -> Bool {
        let key: Key = row.id.key
        let stored = try connection.stored(key)
        if stored == nil, assetKeys[row.id.type] == nil, json.first == UInt8(ascii: "{") {
            try connection.update(key, value: String(decoding: json, as: UTF8.self), base: JSONRepresentation.null.baseText, modified: .now)
            return true
        }
        guard var value = JSONRepresentation(object: json) else {
            preconditionFailure("\(row.id.type) does not encode as a JSON object, so no value of it can be stored.")
        }
        value = adoptingAssets(in: value, type: row.id.type, adopted: adopted)
        var synced = JSONRepresentation.null
        if let stored {
            if let base = stored.synced, let keys = olderSchemas[row.id.type]?.incompatibleKeys(in: base), !keys.isEmpty {
                warn("\(row.id.text) kept \(keys.sorted()) as synced, since \(row.id.type) here cannot read what another version wrote there")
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
        let text: String? = value.storedText
        guard stored?.value != text else { return false }
        try connection.update(key, value: text, base: synced == value ? nil : synced.baseText, modified: .now)
        return true
    }

    /// Deletes the app value `id` with everything its delete rules delete, as `deletion(of:following:)` finds it, and
    /// names each in `ids`.
    private func delete(_ id: Snapshot.ID, in connection: borrowing Connection, changing ids: inout Set<Snapshot.ID>) throws(Error) {
        let deletion = try Self.deletion(of: [id], following: relationships) { (ids) throws(Error) in try references(of: ids, in: connection) }
        for value in deletion.values { try remove(value, in: connection, changing: &ids) }
        for reference in deletion.references {
            try remove(Snapshot.ID(Relationship.Reference.self, id: reference.id, zone: id.zone), in: connection, changing: &ids)
        }
    }

    /// Removes each of `removals`, a context's saved deletions of values and references, as `remove(_:in:changing:)`
    /// removes one, and returns each reference removed, with its zone, when `releasing`, for `.deleteOrphans`.
    ///
    /// Those never synced, every one on `Local`, are deleted outright in one statement for each table, which a save
    /// of thousands of deletions spends most of its time on otherwise. Each other one, synced or not stored, is removed
    /// in turn, a reference known by the `base` its context drafted.
    private func remove(
        _ removals: [(id: Snapshot.ID, base: JSONRepresentation?)], in connection: borrowing Connection, changing ids: inout Set<Snapshot.ID>,
        releasing: Bool
    ) throws(Error) -> [(reference: Relationship.Reference, zone: Zone)] {
        var released: [(reference: Relationship.Reference, zone: Zone)] = []
        var removed: Set<Snapshot.ID> = []
        let (references, values) = (removals.filter { $0.id.type == Relationship.Reference.typeName }, removals.filter { $0.id.type != Relationship.Reference.typeName })
        if !values.isEmpty {
            let list: String = JSONRepresentation.array(values.map { .array([.string($0.id.key.zone), .string($0.id.key.owner), .string($0.id.type), .string($0.id.id)]) }).text
            for columns in try connection.execute(#"""
                DELETE FROM "values" WHERE base = 'null' AND value IS NOT NULL
                AND (zone, owner, type, id) IN (SELECT value ->> 0, value ->> 1, value ->> 2, value ->> 3 FROM json_each(?))
                RETURNING zone, owner, type, id
                """#, [list]) {
                if let id = Snapshot.ID(columns: columns) { removed.insert(id) }
            }
        }
        if !references.isEmpty {
            let list: String = JSONRepresentation.array(references.map { .array([.string($0.id.key.zone), .string($0.id.key.owner), .string($0.id.id)]) }).text
            for columns in try connection.execute(#"""
                DELETE FROM "references" WHERE base = 'null' AND timestamp IS NOT NULL
                AND (zone, owner, id) IN (SELECT value ->> 0, value ->> 1, value ->> 2 FROM json_each(?))
                RETURNING zone, owner, 'Reference', id, source_type, source_path, source_id, target_type, target_path, target_id, timestamp
                """#, [list]) {
                guard let id = Snapshot.ID(columns: columns) else { continue }
                removed.insert(id)
                if releasing, let reference = Relationship.Reference(columns: Array(columns.dropFirst(4))) { released.append((reference, id.zone)) }
            }
        }
        ids.formUnion(removed)
        for (id, base) in removals where !removed.contains(id) {
            try remove(id, in: connection, changing: &ids)
            if releasing, id.type == Relationship.Reference.typeName, let reference = try? base?.decode(Relationship.Reference.self) {
                released.append((reference, id.zone))
            }
        }
        return released
    }

    /// Removes the app value `id`, outright when it never synced, otherwise as a removal to send, and names it in `ids`
    /// when there was one to remove.
    private func remove(_ id: Snapshot.ID, in connection: borrowing Connection, changing ids: inout Set<Snapshot.ID>) throws(Error) {
        let key: Key = id.key
        guard let stored = try connection.stored(key), stored.value != nil else { return }
        ids.insert(id)
        // Never synced, so no server holds it and nothing is read: the most common removal, a value or reference made
        // on this device, as every one on `Local` is.
        if stored.base == "null" { return try connection.delete(key) }
        guard let current = stored.current else {
            log("unreadable value removed locally only", for: id)
            return try connection.delete(key)
        }
        let synced = stored.synced ?? current
        if stored.synced == nil { log("unreadable local changes, measured from the stored value", for: id) }
        if synced == .null {
            try connection.delete(key)
        } else {
            try connection.update(key, value: nil, base: synced.baseText, modified: .now)
        }
    }
}

extension Database.Snapshot {
    /// A row from the app that saves `value` in `zone`.
    ///
    /// - Throws: `DatabaseError.invalidValue` when `value` cannot be encoded, such as one holding `Double.nan`.
    init<T: Codable & Identifiable>(_ value: T, zone: Zone) throws(DatabaseError) where T.ID: Codable & Sendable {
        try self.init(id: ID(T.self, id: value.id, zone: zone), encoding: value)
    }

    /// A row from the app that removes the value of `type` with `id` from `zone`.
    init<T: Identifiable>(removing type: T.Type, id: T.ID, zone: Zone) where T.ID: Codable & Sendable {
        self.init(id: ID(type, id: id, zone: zone), json: nil, tag: nil)
    }

    /// A row from the app that saves the source `address` carries, as its property was read, in `zone`. The address
    /// names its row, so a value stored under a key, as `@DataStorage` stores one, is its stored row, and a fetched
    /// value is its own.
    ///
    /// - Precondition: the address was reported by reading a value's property, which carries its source.
    /// - Throws: `DatabaseError.invalidValue` when the source cannot be encoded.
    init(sourceAt address: Relationship.Address, zone: Zone) throws(DatabaseError) {
        // `Relationship.Address.reported(by:)` returns only an address that names its source, and reading carries it.
        guard let value: any Encodable & Sendable = address.value, let source: Relationship.Reference.Path = address.source else {
            preconditionFailure("\(address) carries no source value.")
        }
        // A path keeps its value's id as JSON text.
        try self.init(id: ID(type: source.type, stored: source.id, zone: zone), encoding: value)
    }

    /// A row from the app that stores `value` under `key` in `zone`.
    ///
    /// - Throws: `DatabaseError.invalidValue` when `value` cannot be encoded.
    init<T: Codable>(_ value: T, forKey key: String, zone: Zone) throws(DatabaseError) {
        try self.init(id: ID(T.self, forKey: key, zone: zone), encoding: value)
    }

    /// A row from the app that removes the value of `type` stored under `key` in `zone`.
    init<T>(removing type: T.Type, forKey key: String, zone: Zone) {
        self.init(id: ID(type, forKey: key, zone: zone), json: nil, tag: nil)
    }

    /// A row from the app that saves `value` at `id`, encoded as canonical JSON.
    ///
    /// A value JSON cannot hold, such as `Double.nan` or an infinity, or an `encode(to:)` that throws, is data the app
    /// can meet at any time, not a mistake in its code, so it throws rather than stop the app.
    ///
    /// - Throws: `DatabaseError.invalidValue` naming the value and the key it failed at, such as
    ///   `Note "1" cannot be stored, at .ratio: Unable to encode Double.nan directly in JSON.`
    private init(id: ID, encoding value: some Encodable) throws(DatabaseError) {
        let json: Data
        do { json = try JSONEncoder.canonical.encode(value) } catch {
            // Where the encoder stopped, such as `.ratio` or `.scores[2]`, and why.
            var place: String = ""
            var reason: String = error.localizedDescription
            if case .invalidValue(_, let context) = error as? EncodingError {
                place = context.codingPath.map { key in key.intValue.map { "[\($0)]" } ?? ".\(key.stringValue)" }.joined()
                reason = context.debugDescription
            }
            throw .invalidValue("\(id.type) \(id.id) cannot be stored\(place.isEmpty ? "" : ", at \(place)"): \(reason)")
        }
        self.init(id: id, json: json, tag: nil)
    }
}

extension Database.Snapshot.ID {
    /// The address of the value of `type` stored under `key` in `zone`, under its storage name, such as
    /// `DataStorage_Preferences`, which no query of `Preferences` reads.
    init<T>(_ type: T.Type, forKey key: String, zone: Zone) {
        self.init(type: String(storageOf: String(describing: type)), id: key, zone: zone)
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
