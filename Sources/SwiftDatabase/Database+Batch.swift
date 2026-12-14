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
            /// Edits each stored value the SQL condition `selecting` builds names, as it is when this change applies.
            /// `edit` takes a value's address, its JSON and what fills its references, and returns its edited JSON, or
            /// `nil` when its type cannot read it or the edit changed nothing.
            case updating(
                selecting: @Sendable (Database) throws(Error) -> (condition: String, arguments: [(any Sendable)?]),
                edit: @Sendable (Database, Snapshot.ID, Data, [CodingUserInfoKey: any Sendable]) -> Data?
            )
        }

        /// Inserts `value` in `zone`, or replaces the stored value with the same id, as an upsert. To change what is
        /// stored, rather than replace it with a copy read earlier, use `update(_:id:in:_:)`.
        ///
        /// Top-level keys the registered type does not declare, such as a newer version's, are kept from the stored
        /// value, so an older app never removes them. So is each synced key the registered type cannot read, such as
        /// another version's change of type or a case this app does not know, so this app never uploads its own shape
        /// over it. The rest is saved and sent.
        ///
        /// - Precondition: `T` is registered, and `value` encodes as a JSON object, unlike a type whose `encode(to:)`
        ///   writes a single value. Either mistake stops the app as the transaction applies it.
        public mutating func insert<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) where T.ID: Codable & Sendable {
            changes.append(.row(Snapshot(value, zone: zone)))
        }

        /// Edits the value of `type` with `id` in `zone` as `edit` says, applied to the value saved when the transaction
        /// writes, so nothing saved since the app read it is lost, as SQL's `UPDATE … SET opens = opens + 1` is.
        ///
        /// ```swift
        /// try database.transaction { batch in
        ///     batch.update(Note.self, id: id) { $0.opens += 1 }
        /// }
        /// ```
        ///
        /// `insert(_:in:)` replaces what is saved with the value the app holds, so a background task that reads a value,
        /// changes it and inserts it can undo a change saved in between. `update` reads and writes at once.
        ///
        /// A value that is missing, deleted or that `T` cannot read is left as it is, and `edit` never runs, as an
        /// `UPDATE` matching no row changes nothing. `edit` sees the changes made earlier in this transaction, and the
        /// value's references as saved. An edit that changes nothing writes nothing. The edited value is saved as
        /// `insert(_:in:)` saves it, so keys a newer version wrote are kept.
        ///
        /// `edit` runs inside the transaction, while the database is held, so it must not use the database.
        ///
        /// - Precondition: `edit` keeps the value's `id`.
        public mutating func update<T: Codable & Identifiable>(
            _ type: T.Type, id: T.ID, in zone: Zone = .default, _ edit: @escaping @Sendable (inout T) -> Void
        ) where T.ID: Codable & Sendable {
            let address = Snapshot.ID(type, id: id, zone: zone)
            changes.append(.updating(selecting: { _ in Database.condition(for: address) }, edit: Self.editing(type, keeping: { AnyHashable($0.id) }, with: edit)))
        }

        /// Edits each value of `type` in `zone` that `predicate` accepts as `edit` says, as `update(_:id:in:_:)` edits
        /// one, and as SQL's `UPDATE … WHERE` or Core Data's `NSBatchUpdateRequest` edit many.
        ///
        /// ```swift
        /// try database.transaction { batch in
        ///     batch.update(Note.self, where: #Predicate { $0.isDone }) { $0.isArchived = true }
        /// }
        /// ```
        ///
        /// The predicate selects among the values saved when the transaction writes, earlier changes in it included.
        /// The transaction throws `DatabaseError.unsupportedPredicate`, saving nothing, when SQLite cannot run part of
        /// `predicate`, as `fetch(_:where:sortBy:offset:limit:in:)` does.
        public mutating func update<T: Codable & Identifiable>(
            _ type: T.Type, where predicate: Predicate<T>, in zone: Zone = .default, _ edit: @escaping @Sendable (inout T) -> Void
        ) where T.ID: Codable & Sendable {
            let name: String = String(describing: type)
            changes.append(.updating(selecting: { (database) throws(Error) in
                var arguments: [(any Sendable)?] = []
                let condition: String = try database.condition(of: name, where: predicate, excluding: [], in: zone, arguments: &arguments)
                return (condition, arguments)
            }, edit: Self.editing(type, keeping: { AnyHashable($0.id) }, with: edit)))
        }

        /// Edits the value of `type` stored under `key` in `zone` as `edit` says, as `update(_:id:in:_:)` edits a value,
        /// so `@DataStorage` and other writers never lose each other's changes.
        ///
        /// ```swift
        /// try database.transaction { $0.update(Preferences.self, forKey: "preferences") { $0.launches += 1 } }
        /// ```
        ///
        /// Nothing stored under `key` is left as nothing: insert a first value with `insert(_:forKey:in:)`. The
        /// transaction throws `DatabaseError.schema` when `T` is not registered.
        public mutating func update<T: Codable>(
            _ type: T.Type, forKey key: String, in zone: Zone = .default, _ edit: @escaping @Sendable (inout T) -> Void
        ) {
            let address = Snapshot.ID(type, forKey: key, zone: zone)
            changes.append(.updating(selecting: { (database) throws(Error) in
                guard database.schemas[address.type] != nil else {
                    throw .schema("\(T.self) is not registered, so no value of it can be stored under \"\(key)\".")
                }
                return Database.condition(for: address)
            }, edit: Self.editing(type, with: edit)))
        }

        /// The edit `update` applies to each value of `type` it selects: decoded as `fetch` decodes it, edited, and
        /// encoded, or `nil` when `type` cannot read it or `edit` changed nothing.
        ///
        /// - Precondition: `edit` keeps what `id` reads, the value's `id`, which is part of its address.
        private static func editing<T: Codable>(
            _ type: T.Type, keeping id: (@Sendable (T) -> AnyHashable)? = nil, with edit: @escaping @Sendable (inout T) -> Void
        ) -> @Sendable (Database, Snapshot.ID, Data, [CodingUserInfoKey: any Sendable]) -> Data? {
            { database, address, json, userInfo in
                guard var value: T = database.decode(type, from: json, id: address, userInfo: userInfo) else { return nil }
                let original: AnyHashable? = id?(value)
                let before: Data = encoded(value)
                edit(&value)
                precondition(id?(value) == original, "An update cannot change the id of \(address.text).")
                let after: Data = encoded(value)
                return after == before ? nil : after
            }
        }

        /// `value` as JSON with sorted keys, so two encodings of equal values are equal.
        ///
        /// - Precondition: `value` encodes as JSON.
        private static func encoded(_ value: some Encodable) -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            do { return try encoder.encode(value) } catch { preconditionFailure("Cannot encode \(type(of: value)): \(error)") }
        }

        /// Inserts each of `values` in `zone`.
        public mutating func insert<T: Codable & Identifiable>(_ values: [T], in zone: Zone = .default) where T.ID: Codable & Sendable {
            changes += values.map { .row(Snapshot($0, zone: zone)) }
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
        /// The transaction throws `DatabaseError.schema` when `T` is not registered.
        ///
        /// - Precondition: `value` encodes as a JSON object, unlike a type whose `encode(to:)` writes a single value.
        public mutating func insert<T: Codable>(_ value: T, forKey key: String, in zone: Zone = .default) {
            changes.append(.row(Snapshot(value, forKey: key, zone: zone)))
        }

        /// Deletes the value of `type` stored under `key` in `zone` with every reference it holds, following each
        /// delete rule, as `UserDefaults.removeObject(forKey:)` does, so `@DataStorage` reads its default again.
        public mutating func delete<T: Codable>(_ type: T.Type, forKey key: String, in zone: Zone = .default) {
            changes.append(.row(Snapshot(removing: type, forKey: key, zone: zone)))
        }

        /// Adds `target` to the `@References` property at `keyPath` of `source` in `zone`, from either side, as a
        /// context's `insert(_:into:at:)` does.
        ///
        /// ```swift
        /// try database.transaction { batch in
        ///     batch.insert(note, into: folder, at: \.notes)
        ///     batch.insert(tag, into: note, at: \.tags)
        /// }
        /// ```
        ///
        /// A side holding one value holds only the new one, so adding a note to a folder takes it out of its old
        /// folder. A reference already there keeps its place. A source or target with no saved value is inserted, as
        /// `insert(_:in:)` inserts it, so a new folder and a new note are related in one call.
        ///
        /// `transaction(_:)` throws `DatabaseError.schema`, saving nothing, when `keyPath` is not a `@References`
        /// property pointing at `Target`, or relates a value to itself through one property.
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, References<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(source, holding: source[keyPath: keyPath], zone: zone), target: Snapshot(target, zone: zone), name: keyPath.referenceName, isAdded: true))
        }

        /// Sets the `@Reference` property at `keyPath` of `source` in `zone` to `target`, replacing what it held, as
        /// `insert(_:into:at:in:)` adds to a `@References` property.
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Reference<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(source, holding: source[keyPath: keyPath].references, zone: zone), target: Snapshot(target, zone: zone), name: keyPath.referenceName, isAdded: true))
        }

        /// Adds a reference to the value with `targetID` to the `@References` property at `keyPath` of the value with
        /// `sourceID` in `zone`, as `insert(_:into:at:in:)` adds one between values, for an import or a seed that has
        /// only ids:
        ///
        /// ```swift
        /// try database.transaction { batch in
        ///     for line in invoiceLines { batch.insert(id: line.trackID, into: line.playlistID, at: \Playlist.tracks) }
        /// }
        /// ```
        ///
        /// Unlike the value form it inserts no value, so both values should be saved, before or in the same batch.
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, into sourceID: Source.ID, at keyPath: KeyPath<Source, References<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.referenceName, isAdded: true))
        }

        /// Sets the `@Reference` property at `keyPath` of the value with `sourceID` in `zone` to the value with
        /// `targetID`, replacing what it held, as `insert(id:into:at:in:)` adds to a `@References` property.
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, into sourceID: Source.ID, at keyPath: KeyPath<Source, Reference<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.referenceName, isAdded: true))
        }

        /// Removes the value with `targetID` from the `@References` property at `keyPath` of the value with `sourceID`
        /// in `zone`. Both values stay.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, from sourceID: Source.ID, at keyPath: KeyPath<Source, References<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.referenceName, isAdded: false))
        }

        /// Removes the value with `targetID` from the `@Reference` property at `keyPath` of the value with `sourceID`
        /// in `zone`. Both values stay.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, from sourceID: Source.ID, at keyPath: KeyPath<Source, Reference<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.referenceName, isAdded: false))
        }

        /// Removes `target` from the `@References` property at `keyPath` of `source` in `zone`. Both values stay, whatever
        /// the delete rule.
        ///
        /// ```swift
        /// try database.transaction { batch in batch.remove(tag, from: note, at: \.tags) }
        /// ```
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, References<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(source, holding: source[keyPath: keyPath], zone: zone), target: Snapshot(removing: Target.self, id: target.id, zone: zone),
                                      name: keyPath.referenceName, isAdded: false))
        }

        /// Removes `target` from the `@Reference` property at `keyPath` of `source` in `zone`. Both values stay.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Reference<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(source, holding: source[keyPath: keyPath].references, zone: zone), target: Snapshot(removing: Target.self, id: target.id, zone: zone),
                                      name: keyPath.referenceName, isAdded: false))
        }

        /// Adds `target` to the `@Relationships` property at `keyPath` of `source` in `zone`, after the others, as
        /// `insert(_:into:at:in:)` adds to a `@References` property:
        ///
        /// ```swift
        /// try database.transaction { batch in batch.insert(book, into: shelf, at: \.$books) }
        /// ```
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Relationships<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let references: References<Target> = source[keyPath: keyPath].references
            changes.append(.reference(source: Snapshot(source, holding: references, zone: zone), target: Snapshot(target, zone: zone),
                                      name: references.source?.path, isAdded: true))
        }

        /// Adds a reference to the value with `targetID` to the `@Relationships` property at `keyPath` of the value with
        /// `sourceID` in `zone`, as `insert(id:into:at:in:)` adds one to a `@References` property, inserting no value:
        ///
        /// ```swift
        /// batch.insert(id: "b1", into: "s1", at: \Shelf.$books)
        /// ```
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, into sourceID: Source.ID, at keyPath: KeyPath<Source, Relationships<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.relationshipEnd()?.path, isAdded: true))
        }

        /// Removes `target` from the `@Relationships` property at `keyPath` of `source` in `zone`. Both values stay,
        /// unless the property is `.deleteOrphans` and nothing holds `target` when the transaction ends.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Relationships<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let references: References<Target> = source[keyPath: keyPath].references
            changes.append(.reference(source: Snapshot(source, holding: references, zone: zone), target: Snapshot(removing: Target.self, id: target.id, zone: zone),
                                      name: references.source?.path, isAdded: false))
        }

        /// Removes the value with `targetID` from the `@Relationships` property at `keyPath` of the value with `sourceID`
        /// in `zone`, as `remove(_:from:at:in:)` does.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, from sourceID: Source.ID, at keyPath: KeyPath<Source, Relationships<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.relationshipEnd()?.path, isAdded: false))
        }

        /// Points the `@Relationship` property at `keyPath` of `source` in `zone` at `target`, replacing what it held:
        ///
        /// ```swift
        /// try database.transaction { batch in batch.insert(folder, into: note, at: \.$folder) }
        /// ```
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Related<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let references: References<Target> = source[keyPath: keyPath].references
            changes.append(.reference(source: Snapshot(source, holding: references, zone: zone), target: Snapshot(target, zone: zone),
                                      name: references.source?.path, isAdded: true))
        }

        /// Points the `@Relationship` property at `keyPath` of the value with `sourceID` in `zone` at the value with
        /// `targetID`, replacing what it held, inserting no value.
        public mutating func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, into sourceID: Source.ID, at keyPath: KeyPath<Source, Related<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.relationshipEnd()?.path, isAdded: true))
        }

        /// Removes `target` from the `@Relationship` property at `keyPath` of `source` in `zone`, when it holds it,
        /// as the `@Relationships` overload does.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Related<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let references: References<Target> = source[keyPath: keyPath].references
            changes.append(.reference(source: Snapshot(source, holding: references, zone: zone), target: Snapshot(removing: Target.self, id: target.id, zone: zone),
                                      name: references.source?.path, isAdded: false))
        }

        /// Removes the value with `targetID` from the `@Relationship` property at `keyPath` of the value with
        /// `sourceID` in `zone`, as `remove(_:from:at:in:)` does.
        public mutating func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            id targetID: Target.ID, from sourceID: Source.ID, at keyPath: KeyPath<Source, Related<Target>>, in zone: Zone = .default
        ) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            changes.append(.reference(source: Snapshot(removing: Source.self, id: sourceID, zone: zone), target: Snapshot(removing: Target.self, id: targetID, zone: zone),
                                      name: keyPath.relationshipEnd()?.path, isAdded: false))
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
    /// Each `@Reference` and `@References` property holds the value's saved references.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Zone = .default) throws(Error) -> T? where T.ID: Codable & Sendable {
        let identifier = Snapshot.ID(type, id: id, zone: zone)
        let (condition, arguments) = Self.condition(for: identifier)
        guard let text = try execute(#"SELECT value FROM "values" WHERE "# + condition, arguments).first?.first as? String else { return nil }
        let userInfo: [CodingUserInfoKey: any Sendable] = try referenceInfo(for: identifier)
        return decode(type, from: resolvingAssets(in: Data(text.utf8), type: identifier.type), id: identifier, userInfo: userInfo)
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
        let userInfo: [CodingUserInfoKey: any Sendable] = try referenceInfo(for: identifier)
        let (condition, arguments) = Self.condition(for: identifier)
        if let text = try execute(#"SELECT value FROM "values" WHERE "# + condition, arguments).first?.first as? String,
           let value: T = decode(T.self, from: resolvingAssets(in: Data(text.utf8), type: identifier.type), id: identifier, userInfo: userInfo) {
            return value
        }
        // Read as if stored, so its references name where it is stored. A type without any needs no reading.
        guard !userInfo.isEmpty, let json: Data = try? JSONEncoder().encode(defaultValue) else { return defaultValue }
        return decode(T.self, from: json, id: identifier, userInfo: userInfo) ?? defaultValue
    }

    /// The value `reference` points at, or `nil` when it is empty or its target was deleted.
    ///
    /// It is read from the zone of the value holding `reference`, since references never cross zones, or from
    /// `Zone.default` for a value made in code.
    ///
    /// ```swift
    /// let folder: Folder? = try database.fetch(note.folder)
    /// ```
    public func fetch<T: Codable & Identifiable>(_ reference: Reference<T>) throws(Error) -> T? where T.ID: Codable & Sendable {
        guard let id: T.ID = reference.id else { return nil }
        return try fetch(T.self, id: id, in: reference.references.zone.flatMap { try? $0.decode(Zone.self) } ?? Zone.default)
    }

    /// The values `references` point at, in their order, leaving out any deleted one, read from the zone of the value
    /// holding them, as `fetch(_:)` reads one reference.
    ///
    /// ```swift
    /// let tags: [Tag] = try database.fetch(note.tags)
    /// ```
    public func fetch<T: Codable & Identifiable>(_ references: References<T>) throws(Error) -> [T] where T.ID: Codable & Sendable {
        let zone: Zone = references.zone.flatMap { try? $0.decode(Zone.self) } ?? Zone.default
        var values: [T] = []
        for id in references.ids {
            if let value: T = try fetch(T.self, id: id, in: zone) { values.append(value) }
        }
        return values
    }

    /// The value of `type` that `json` holds for `id`, decoded as `fetch` describes with `userInfo`, which fills its
    /// relationships, or `nil` when `type` cannot read it.
    func decode<T: Decodable>(_ type: T.Type, from json: Data, id: Snapshot.ID, userInfo: [CodingUserInfoKey: any Sendable]) -> T? {
        let decoder = JSONDecoder()
        decoder.userInfo = userInfo
        do { return try decoder.decode(type, from: json, defaults: Self.defaults) } catch {
            // A value this version cannot read means a property's type changed in a way this version cannot take.
            warn("\(id.text) cannot be read as \(T.self), fetched as missing: \(error)")
            return nil
        }
    }

    /// Applies the app's changes, in order, in one transaction.
    ///
    /// A deletion follows the delete rules, and a reference change finds the references it replaces, each against what
    /// is saved when it applies. A context's `editing` changes do neither, since the context already did.
    func apply(_ changes: [Batch.Change]) throws(Error) {
        guard !changes.isEmpty else { return }
        let referenceType: String = String(describing: Relationship.Reference.self)
        try write(by: nil) { (connection, ids) throws(Error) in
            // Each reference removed without deleting a value, with its zone, whose `.deleteOrphans` ends are checked once
            // every change is written.
            var released: [(reference: Relationship.Reference, zone: Zone)] = []
            for change in changes {
                switch change {
                case .row(let row):
                    // A value of a type that is not registered has no schema to be saved by, whether stored under a key
                    // or as itself. Deleting one by id is harmless, so only a value to store is refused: under a key
                    // as `fetch(forKey:)` refuses it, and as itself as a mistake in the code, as `Context.insert` does.
                    if row.id.type.isStorageName, schemas[row.id.type] == nil {
                        throw .schema("\(row.id.type.dropFirst(String(storageOf: "").count)) is not registered, so no value of it can be stored under \(row.id.id.text).")
                    }
                    precondition(row.json == nil || row.id.type.isStorageName || types[row.id.type] != nil,
                                 "\(row.id.type) is not registered, so no value of it can be stored. Add it to Database(for:).")
                    guard let json = row.json else {
                        let deletion = try Self.deletion(of: row.id, following: relationships) { (id) throws(Error) in try references(of: id, in: connection) }
                        let removed: [Snapshot.ID] = deletion.values + deletion.references.map { Snapshot.ID(Relationship.Reference.self, id: $0.id, zone: row.id.zone) }
                        for id in removed {
                            try remove(Snapshot(id: id, json: nil, tag: nil), in: connection)
                            ids.insert(id)
                        }
                        continue
                    }
                    try store(row, json: json, in: connection)
                    ids.insert(row.id)
                case .reference(let source, let target, let name, let isAdded):
                    let found = try Self.reference(from: source.id, at: name, to: target.id, following: relationships)
                    let referenceID = Snapshot.ID(Relationship.Reference.self, id: found.reference.id, zone: source.id.zone)
                    guard isAdded else {
                        try remove(Snapshot(id: referenceID, json: nil, tag: nil), in: connection)
                        ids.insert(referenceID)
                        released.append((found.reference, source.id.zone))
                        continue
                    }
                    for value in [source, target] {
                        guard let json = value.json, try connection.stored(value.id.key)?.value == nil else { continue }
                        try store(value, json: json, in: connection)
                        ids.insert(value.id)
                    }
                    // Added already, so it keeps its timestamp and its place.
                    guard try !connection.holds(referenceID.key) else { continue }
                    // Each side holding one value lets go of the one it held, such as the note's old folder.
                    for end in found.replacing {
                        for old in try references(at: [end.path], in: source.id.zone, in: connection) {
                            let oldID = Snapshot.ID(Relationship.Reference.self, id: old.id, zone: source.id.zone)
                            try remove(Snapshot(id: oldID, json: nil, tag: nil), in: connection)
                            ids.insert(oldID)
                            released.append((old, source.id.zone))
                        }
                    }
                    try connection.update(referenceID.key, adding: found.reference, modified: .now)
                    ids.insert(referenceID)
                case .editing(let row, let base):
                    var json: Data? = row.json
                    // Merged under the lock, so nothing saved between the read and this write is lost.
                    if let data = row.json, let ours = JSONRepresentation(object: data),
                       let current = try connection.stored(row.id.key)?.current, current != .null, current != base,
                       let text = merging(ours, from: base, onto: current, type: row.id.type)?.storedText {
                        json = Data(text.utf8)
                    }
                    let edited = Snapshot(id: row.id, json: json, tag: nil)
                    if let json {
                        try store(edited, json: json, in: connection)
                    } else {
                        try remove(edited, in: connection)
                        // A context's removed reference, saved.
                        if row.id.type == referenceType, let reference = try? base?.decode(Relationship.Reference.self) {
                            released.append((reference, row.id.zone))
                        }
                    }
                    ids.insert(row.id)
                case .updating(let selecting, let edit):
                    // Read under the lock, so nothing saved since the app read a value is lost.
                    let (condition, arguments) = try selecting(self)
                    var rows: [(id: Snapshot.ID, json: String)] = []
                    for columns in try connection.execute(#"SELECT zone, owner, type, id, value FROM "values" WHERE value IS NOT NULL AND (\#(condition))"#, arguments) {
                        guard let id = Snapshot.ID(columns: columns), let json = columns[4] as? String else { continue }
                        rows.append((id, json))
                    }
                    // Every value's references in one statement, sorted out by value, rather than a statement for each.
                    let referenced: [Snapshot.ID] = rows.map(\.id).filter { schemas[$0.type]?.referenceNames.isEmpty == false }
                    let references: [[String]: [Relationship.Reference]] = referenced.isEmpty ? [:] : .init(byEnd: try self.references(of: referenced, in: connection))
                    for (id, json) in rows {
                        let userInfo: [CodingUserInfoKey: any Sendable] = schemas[id.type]?.referenceNames.isEmpty == false
                            ? [.references: references[[id.type, id.id.text], default: []], .holder: id.id, .holderType: id.type, .zone: JSONRepresentation(identifier: id.zone)]
                            : [:]
                        guard let edited: Data = edit(self, id, resolvingAssets(in: Data(json.utf8), type: id.type), userInfo) else { continue }
                        try store(Snapshot(id: id, json: edited, tag: nil), json: edited, in: connection)
                        ids.insert(id)
                    }
                case .zone(let zone):
                    let (condition, arguments) = Self.condition(for: zone)
                    for columns in try connection.execute("SELECT \(Snapshot.ID.columns) FROM snapshots WHERE value IS NOT NULL AND " + condition, arguments) {
                        guard let id = Snapshot.ID(columns: columns) else { continue }
                        try remove(Snapshot(id: id, json: nil, tag: nil), in: connection)
                        ids.insert(id)
                    }
                }
            }

            // Each value a `.deleteOrphans` property let go of by removing its reference, rather than by deleting its
            // holder, is deleted, by its own rules, when nothing holds it now that every change is written. So a value
            // moved within one save, removed from one holder and added to another, stays.
            var candidates: [Snapshot.ID] = []
            for (reference, zone) in released {
                for (near, far) in [(reference.source, reference.target), (reference.target, reference.source)] {
                    guard let path = near.path, relationships["\(near.type).\(path)"]?.deleteRule == .deleteOrphans,
                          let id = JSONRepresentation(text: far.id) else { continue }
                    let candidate = Snapshot.ID(type: far.type, id: id, zone: zone)
                    if !candidates.contains(candidate) { candidates.append(candidate) }
                }
            }
            for candidate in candidates {
                guard try connection.stored(candidate.key)?.value != nil else { continue }
                // Its own one-sided references never keep it, as `deleteOrphans` describes.
                let isOrphan: Bool = try references(of: candidate, in: connection).allSatisfy { reference in
                    let isSource: Bool = reference.source.type == candidate.type && reference.source.id == candidate.id.text
                    let far: Relationship.Reference.Path = isSource ? reference.target : reference.source
                    return (isSource && far.path == nil) || (far.type == candidate.type && far.id == candidate.id.text)
                }
                guard isOrphan else { continue }
                let deletion = try Self.deletion(of: candidate, following: relationships) { (id) throws(Error) in try references(of: id, in: connection) }
                let removed: [Snapshot.ID] = deletion.values + deletion.references.map { Snapshot.ID(Relationship.Reference.self, id: $0.id, zone: candidate.zone) }
                for id in removed {
                    try remove(Snapshot(id: id, json: nil, tag: nil), in: connection)
                    ids.insert(id)
                }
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
                removed += try references(of: value, in: connection).map { ($0, value.zone) }
            }
            for id in merged {
                guard let text = try connection.stored(id.key)?.value,
                      let reference = try? JSONDecoder().decode(Relationship.Reference.self, from: Data(text.utf8)) else { continue }
                for end in [reference.source, reference.target] {
                    guard let path = end.path, relationships["\(end.type).\(path)"]?.isMany == false,
                          let value = JSONRepresentation(text: end.id).map({ Snapshot.ID(type: end.type, id: $0, zone: id.zone) }) else { continue }
                    // In the order a property reads them, so the last is the one it shows.
                    let held: [Relationship.Reference] = try references(of: value, in: connection)
                        .filter { $0.source == end || $0.target == end }
                        .sorted { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }
                    removed += held.dropLast().map { ($0, id.zone) }
                }
            }
            for (reference, zone) in removed {
                let id = Snapshot.ID(Relationship.Reference.self, id: reference.id, zone: zone)
                try remove(Snapshot(id: id, json: nil, tag: nil), in: connection)
                ids.insert(id)
            }
        }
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
                try remove(Snapshot(id: id, json: nil, tag: nil), in: connection)
                ids.insert(id)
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

    /// Every value deleting `id` deletes, starting with `id`, and every reference touching one of them, by the delete
    /// rules in `relationships`, reading each value's references through `references`.
    ///
    /// Every reference of a deleted value goes, which is all `.nullify` does. `.cascade` deletes each target.
    /// `.deleteOrphans` deletes each target that no reference outside the deletion still touches, checked again
    /// whenever the deletion grows, so a target that only another deleted target held goes too. A value's own one-sided
    /// references never keep it, and neither does a reference to itself. Each value deleted follows its own rules.
    ///
    /// A context reads its drafts over what is saved, and a batch reads what is saved as it applies, so both delete
    /// the same values.
    static func deletion(
        of id: Snapshot.ID, following relationships: [String: Relationship.Pairing], references: (Snapshot.ID) throws(Error) -> [Relationship.Reference]
    ) throws(Error) -> (values: [Snapshot.ID], references: [Relationship.Reference]) {
        /// The end of `reference` holding `value`, then the other end, and the value at the other end.
        func ends(of reference: Relationship.Reference, from value: Snapshot.ID) -> (near: Relationship.Reference.Path, far: Relationship.Reference.Path, other: Snapshot.ID?) {
            let isSource: Bool = reference.source.type == value.type && reference.source.id == value.id.text
            let (near, far) = isSource ? (reference.source, reference.target) : (reference.target, reference.source)
            return (near, far, JSONRepresentation(text: far.id).map { Snapshot.ID(type: far.type, id: $0, zone: value.zone) })
        }

        // Each value to delete, in the order the rules reach it, and the same as a set, and every reference touching
        // one, by id.
        var values: [Snapshot.ID] = [id]
        var deleted: Set<Snapshot.ID> = [id]
        var found: [UUID: Relationship.Reference] = [:]
        // Each `.deleteOrphans` target, in the order it was reached.
        var candidates: [Snapshot.ID] = []
        // The references touching each value, read once, since a candidate may be checked again and then walked.
        var read: [Snapshot.ID: [Relationship.Reference]] = [:]
        func touching(_ value: Snapshot.ID) throws(Error) -> [Relationship.Reference] {
            if let cached = read[value] { return cached }
            let fresh: [Relationship.Reference] = try references(value)
            read[value] = fresh
            return fresh
        }
        var walked: Int = 0
        while walked < values.count {
            while walked < values.count {
                let current: Snapshot.ID = values[walked]
                walked += 1
                for reference in try touching(current) {
                    found[reference.id] = reference
                    let (near, _, other) = ends(of: reference, from: current)
                    // A one-sided reference's target has no property, so its side only nullifies.
                    let rule: Relationship.DeleteRule = near.path.flatMap { relationships["\(near.type).\($0)"]?.deleteRule } ?? .nullify
                    guard let other, rule != .nullify else { continue }
                    if rule == .cascade {
                        if deleted.insert(other).inserted { values.append(other) }
                    } else if !candidates.contains(other) {
                        candidates.append(other)
                    }
                }
            }
            // Each candidate nothing outside the deletion refers to joins it, and is walked in turn.
            for candidate in candidates where !deleted.contains(candidate) {
                let isOrphan: Bool = try touching(candidate).allSatisfy { reference in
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
        let near = Relationship.Reference.Path(type: source.type, path: name, id: source.id)
        let far = Relationship.Reference.Path(type: target.type, path: relationship.inverse, id: target.id)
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
    private func store(_ row: Snapshot, json: Data, in connection: borrowing Connection) throws(Error) {
        guard var value = JSONRepresentation(object: json) else {
            preconditionFailure("\(row.id.type) does not encode as a JSON object, so no value of it can be stored.")
        }
        value = adoptingAssets(in: value, type: row.id.type)
        let key: Key = row.id.key
        var synced = JSONRepresentation.null
        let stored = try connection.stored(key)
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
        try connection.update(key, value: value.storedText, base: synced == value ? nil : synced.baseText, modified: .now)
    }

    /// Removes an app value: outright when it never synced, otherwise as a removal to send.
    private func remove(_ row: Snapshot, in connection: borrowing Connection) throws(Error) {
        let key: Key = row.id.key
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
            try connection.update(key, value: nil, base: synced.baseText, modified: .now)
        }
    }
}

extension Database.Snapshot {
    /// A row from the app that saves `value` in `zone`.
    ///
    /// - Precondition: `value` encodes as JSON.
    init<T: Codable & Identifiable>(_ value: T, zone: Zone) where T.ID: Codable & Sendable {
        let json: Data
        do { json = try JSONEncoder().encode(value) } catch { preconditionFailure("Cannot encode \(T.self): \(error)") }
        self.init(id: ID(T.self, id: value.id, zone: zone), json: json, tag: nil)
    }

    /// A row from the app that removes the value of `type` with `id` from `zone`.
    init<T: Identifiable>(removing type: T.Type, id: T.ID, zone: Zone) where T.ID: Codable & Sendable {
        self.init(id: ID(type, id: id, zone: zone), json: nil, tag: nil)
    }

    /// A row from the app that saves `source`, the value holding `references`, at the address its references name, so
    /// a value stored under a key, as `@DataStorage` stores one, is its stored row, and a fetched value is its own. A
    /// value made in code names none, so it is `source` in `zone`, as `init(_:zone:)` saves it.
    init<Source: Codable & Identifiable, Target: Identifiable>(_ source: Source, holding references: References<Target>, zone: Zone)
    where Source.ID: Codable & Sendable, Target.ID: Decodable {
        let row = Database.Snapshot(source, zone: zone)
        // A path keeps its value's id as JSON text.
        guard let holder: Relationship.Reference.Path = references.source, let id = JSONRepresentation(text: holder.id) else {
            self = row
            return
        }
        self.init(id: ID(type: holder.type, id: id, zone: zone), json: row.json, tag: nil)
    }

    /// A row from the app that stores `value` under `key` in `zone`.
    ///
    /// - Precondition: `value` encodes as JSON.
    init<T: Codable>(_ value: T, forKey key: String, zone: Zone) {
        let json: Data
        do { json = try JSONEncoder().encode(value) } catch { preconditionFailure("Cannot encode \(T.self): \(error)") }
        self.init(id: ID(T.self, forKey: key, zone: zone), json: json, tag: nil)
    }

    /// A row from the app that removes the value of `type` stored under `key` in `zone`.
    init<T>(removing type: T.Type, forKey key: String, zone: Zone) {
        self.init(id: ID(type, forKey: key, zone: zone), json: nil, tag: nil)
    }
}

extension Database.Snapshot.ID {
    /// The address of the value of `type` stored under `key` in `zone`, under its storage name, such as
    /// `DataStorage_Preferences`, which no query of `Preferences` reads.
    init<T>(_ type: T.Type, forKey key: String, zone: Zone) {
        self.init(type: String(storageOf: String(describing: type)), id: key, zone: zone)
    }
}

extension PartialKeyPath where Root: Decodable {
    /// The name of the `@Reference` or `@References` property this key path reads, such as `"tags"` for `\Note.tags`,
    /// found where the macro stores it, `$._tags`, or `nil` when it reads anything else.
    var referenceName: String? {
        guard let path = JSONRepresentation.Path(keyPath: self), path.count == 1, case .key(let key)? = path.first, key.hasPrefix("_") else { return nil }
        return String(key.dropFirst())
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
