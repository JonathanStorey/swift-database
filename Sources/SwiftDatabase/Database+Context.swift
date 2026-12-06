import CSQLite
public import Foundation
public import Observation
import Versioning

extension Database {
    /// Where the app edits values before saving them, as `ModelContext` is in SwiftData.
    ///
    /// Each change is a draft until `save()`, which writes every draft in one transaction, merged onto whatever was
    /// saved since the draft opened. Reads see the drafts first, then the database, so a view shows the edit as it is
    /// made. Background work keeps using the `Sendable` database itself.
    ///
    /// ```swift
    /// let context = try LocalDatabase.Context(database)
    /// var note = try context.fetch(Note.self, id: id) ?? Note(id: id)
    /// note.title = "Groceries"
    /// context.insert(note)
    /// try context.save()
    /// ```
    @MainActor @Observable
    public final class Context {
        /// The database this context reads from and saves into, as `ModelContext.container`.
        public let database: Database
        /// Each `@Reference` and `@References` property paired with its other side, keyed by path, such as
        /// `"Note.tags"`.
        let relationships: [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule, isSource: Bool)]
        /// The draft of each value this context changed since it last saved or rolled back.
        var drafts: [Row.ID: Draft] = [:]
        /// How many transactions the database has committed since this context began following it. Every read of a
        /// saved value reads it, so a view showing one refreshes when the database changes.
        var revision: Int = 0
        /// Hands each committed transaction to the task following the database, until this context is released.
        private let transactions: AsyncStream<Transaction>.Continuation
        /// Keeps the database's handler that yields to `transactions`.
        private let observer: Observer

        /// A context on `database`, following each transaction it commits from then on.
        ///
        /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when a registered type's relationships do not pair, such as a
        ///   `from:` naming a property that does not point back.
        public init(_ database: Database) throws(Error) {
            relationships = try database.schemas.relationships()
            self.database = database
            let (stream, transactions) = AsyncStream<Transaction>.makeStream()
            self.transactions = transactions
            observer = database.observe { transactions.yield($0) }
            // Started on the main actor, in order, and ended by `deinit`, which finishes the stream.
            Task { [weak self] in
                for await transaction in stream {
                    self?.follow(transaction)
                }
            }
        }

        deinit {
            transactions.finish()
        }

        /// Opens or replaces the draft of `value` in `zone`, which `save()` writes as `Batch.insert` does. Its
        /// relationships are left as they are.
        ///
        /// ```swift
        /// note.title = "Groceries"
        /// context.insert(note, in: "work")
        /// ```
        ///
        /// - Precondition: `value` encodes as a JSON object.
        public func insert<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            draft(of: T.self, id: value.id, in: zone).ours = Row(value, zone: zone).json.flatMap(JSONRepresentation.init(data:))
        }

        /// Deletes the value of `type` with `id` from `zone` with every link touching it, follows each `.cascade`, and
        /// returns the value as it was, or `nil` when there was none or `type` cannot read it.
        ///
        /// Every value the deletion reaches is found before anything changes. A link is deleted from either end, which
        /// is what `.nullify` means, and a `.cascade` property deletes its targets the same way, each by its own rules.
        ///
        /// ```swift
        /// try context.delete(Folder.self, id: id)   // its notes cascade, and every link of each goes
        /// ```
        ///
        /// - Throws: `DatabaseError` with `SQLITE_CONSTRAINT`, changing nothing, when a `.deny` property of any value
        ///   the deletion reaches still holds a target.
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            let value: T? = try fetch(type, id: id, in: zone)
            let identifier = Row.ID(type: String(describing: type), id: id, zone: zone)
            // Each value to delete, in the order the cascade reaches it, and every link touching one, by id.
            var deleted: [Row.ID] = [identifier]
            var links: [UUID: Relationship.Reference] = [:]
            var index: Int = 0
            while index < deleted.count {
                let current: Row.ID = deleted[index]
                index += 1
                for link in try self.links(of: current) {
                    links[link.id] = link
                    let isSource: Bool = link.source.type == current.type && link.source.id == current.id.text
                    let (near, far) = isSource ? (link.source, link.target) : (link.target, link.source)
                    // A pointer's target has no property, so its end of the link only nullifies.
                    switch near.path.flatMap({ relationships["\(near.type).\($0)"]?.deleteRule }) ?? .nullify {
                    case .nullify:
                        break
                    case .deny:
                        throw Error(code: SQLITE_CONSTRAINT, message: "\(near.name) still holds \(far.type) \(far.id), so \(near.type) \(current.id.text) cannot be deleted.")
                    case .cascade:
                        guard let id = JSONRepresentation(text: far.id) else { continue }
                        let target = Row.ID(type: far.type, id: id, zone: zone)
                        if !deleted.contains(target) { deleted.append(target) }
                    }
                }
            }
            draft(of: type, id: id, in: zone).ours = nil
            for other in deleted.dropFirst() {
                draft(for: other).ours = nil
            }
            for link in links.values {
                draft(for: Row.ID(type: String(describing: Relationship.Reference.self), id: link.id, zone: zone)).ours = nil
            }
            return value
        }

        /// Deletes `value` from `zone`, and returns it as it was, or `nil` when there was none.
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            try delete(T.self, id: value.id, in: zone)
        }

        /// The draft of the value of `type` with `id` in `zone`, or else its saved value, decoded as `Database.fetch`
        /// decodes it, or `nil` when it was deleted, there is none, or `type` cannot read it.
        ///
        /// Each `@Reference` and `@References` property holds the value's links as this context has them, unsaved links
        /// included.
        public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            let identifier = Row.ID(type: String(describing: type), id: id, zone: zone)
            _ = revision
            let json: Data?
            if let draft: Draft = drafts[identifier] {
                json = draft.ours.map { Data($0.description.utf8) }
            } else {
                json = try database.rows(where: "id = ?", [identifier.text]).first?.json
            }
            guard let json else { return nil }
            let found: [Relationship.Reference] = try links(of: identifier)
            return database.decode(type, from: json, id: identifier, userInfo: [.links: found, .holder: identifier.id])
        }

        /// Links `target` into the relationship at `keyPath` of `holder`, from either side, as setting it in SwiftData
        /// does.
        ///
        /// ```swift
        /// try context.insert(note, into: folder, at: \.notes)
        /// try context.insert(tag, into: note, at: \.tags)
        /// ```
        ///
        /// A side holding one value holds only the new one, so adding a note to a folder takes it out of its old
        /// folder. A link already there keeps its place, so order never shuffles. A holder or target this context has
        /// no value for is inserted, so a new folder and a new note link in one call.
        ///
        /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when `keyPath` is not a `@References` property pointing at
        ///   `Target`, or links a value to itself through one property.
        public func insert<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into holder: Holder, at keyPath: KeyPath<Holder, [Reference<Target>]>, in zone: Server.Zone
        ) throws(Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: holder, at: keyPath as PartialKeyPath<Holder>, in: zone)
        }

        /// Links `target` into the `@Reference` property at `keyPath` of `holder`, replacing what it held.
        public func insert<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into holder: Holder, at keyPath: KeyPath<Holder, Reference<Target>?>, in zone: Server.Zone
        ) throws(Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: holder, at: keyPath as PartialKeyPath<Holder>, in: zone)
        }

        /// Unlinks `target` from the `@References` property at `keyPath` of `holder`. Both values stay.
        ///
        /// ```swift
        /// try context.remove(tag, from: note, at: \.tags)
        /// ```
        public func remove<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from holder: Holder, at keyPath: KeyPath<Holder, [Reference<Target>]>, in zone: Server.Zone
        ) throws(Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            draft(of: Relationship.Reference.self, id: try link(target, holder, at: keyPath, in: zone).link.id, in: zone).ours = nil
        }

        /// Unlinks `target` from the `@Reference` property at `keyPath` of `holder`. Both values stay.
        public func remove<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from holder: Holder, at keyPath: KeyPath<Holder, Reference<Target>?>, in zone: Server.Zone
        ) throws(Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            draft(of: Relationship.Reference.self, id: try link(target, holder, at: keyPath, in: zone).link.id, in: zone).ours = nil
        }

        /// The values of `type` in `zone` that `predicate` accepts, sorted by `sortBy`, past the first `offset`, and at
        /// most `limit` of them, as this context has them, as `ModelContext.fetch(_:)`.
        ///
        /// The answer is exactly what `Database.fetch` would give if every draft were saved: the database answers for
        /// every value this context has not touched, and each drafted value, or value with a drafted link, is read from
        /// the context and tested in Swift. A view reading it refreshes when a draft or the database changes.
        ///
        /// ```swift
        /// let notes: [Note] = try context.fetch(Note.self, where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)])
        /// ```
        public func fetch<T: Codable & Identifiable>(
            _ type: T.Type, where predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = [], offset: Int = 0, limit: Int? = nil, in zone: Server.Zone
        ) throws(Error) -> [T] where T.ID: Codable & Sendable {
            let drafted: Set<Row.ID> = draftedIDs(of: String(describing: type), in: zone)
            var values: [T] = try database.fetch(type, where: predicate, sortBy: sortBy, offset: 0, limit: limit.map { $0 + offset }, excluding: drafted, in: zone)
            guard !drafted.isEmpty else { return Array(values.dropFirst(offset)) }
            values += try draftedValues(of: type, at: drafted, where: predicate, in: zone)
            // In id order first, so values that sort the same keep it, as the database's do.
            values = values
                .sorted { Row.ID(type: String(describing: type), id: $0.id, zone: zone).text < Row.ID(type: String(describing: type), id: $1.id, zone: zone).text }
                .sorted(using: sortBy)
            return Array(values.dropFirst(offset).prefix(limit ?? .max))
        }

        /// How many values of `type` in `zone` `predicate` accepts, as this context has them, as
        /// `ModelContext.fetchCount(_:)`.
        ///
        /// ```swift
        /// let archived: Int = try context.count(Note.self, where: #Predicate { $0.isArchived })
        /// ```
        public func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil, in zone: Server.Zone) throws(Error) -> Int where T.ID: Codable & Sendable {
            let drafted: Set<Row.ID> = draftedIDs(of: String(describing: type), in: zone)
            return try database.count(type, where: predicate, excluding: drafted, in: zone) + draftedValues(of: type, at: drafted, where: predicate, in: zone).count
        }

        /// Whether `save()` has anything to write, as `ModelContext.hasChanges`.
        ///
        /// A draft put back as it was saved, such as a value inserted unchanged, is not a change.
        ///
        /// ```swift
        /// Button("Save") { try? context.save() }.disabled(!context.hasChanges)
        /// ```
        public var hasChanges: Bool {
            drafts.values.contains { $0.ours != $0.base }
        }

        /// Writes every changed draft in one transaction, then reads from the database again.
        ///
        /// Each value merges onto what was saved since its draft opened: ours wins where both changed a key, and a
        /// change to another key is kept. An edited value deleted since is saved again. When the save throws, nothing
        /// is written and every draft stays.
        ///
        /// ```swift
        /// context.insert(note)
        /// try context.save()
        /// ```
        public func save() throws(Error) {
            let changes: [Batch.Change] = drafts.compactMap { id, draft in
                guard draft.ours != draft.base else { return nil }
                return .editing(Row(id: id, json: draft.ours.map { Data($0.description.utf8) }, tag: nil), base: draft.base)
            }
            try database.apply(changes)
            drafts = [:]
        }

        /// Discards every draft, links included, so reads show the saved values again, as `ModelContext.rollback()`.
        ///
        /// ```swift
        /// Button("Cancel", role: .cancel) { context.rollback() }
        /// ```
        public func rollback() {
            drafts = [:]
        }

        /// Brings this context up to date with `transaction`, which the database committed.
        ///
        /// Each draft of a changed value is rebased onto what is saved now: an untouched draft takes the saved value,
        /// an edit is merged onto it as `save()` would merge it, and an edit of a value deleted elsewhere is kept, to be
        /// saved as new. A value deleted by anyone leaves its links behind, since a sync never cascades, so this
        /// context deletes them, as its own change to send, and drops any draft of them.
        func follow(_ transaction: Transaction) {
            revision += 1
            let linkType: String = String(describing: Relationship.Reference.self)
            var dangling: [(link: Relationship.Reference, zone: Server.Zone)] = []
            for id in transaction.ids {
                guard let rows: [Row] = try? database.rows(where: "id = ?", [id.text]) else { continue }
                let saved: JSONRepresentation? = rows.first?.json.flatMap(JSONRepresentation.init(data:))
                if let draft: Draft = drafts[id], draft.base != saved {
                    if draft.ours == draft.base {
                        draft.ours = saved
                    } else if let ours: JSONRepresentation = draft.ours, let saved {
                        draft.ours = database.merging(ours, from: draft.base, onto: saved, type: id.type) ?? ours
                    }
                    draft.base = saved
                }
                if saved == nil, id.type != linkType, let links: [Relationship.Reference] = try? self.links(of: id) {
                    dangling += links.map { (link: $0, zone: id.zone) }
                }
            }
            guard !dangling.isEmpty else { return }
            for (link, zone) in dangling {
                drafts[Row.ID(type: linkType, id: link.id, zone: zone)] = nil
            }
            do {
                try database.transaction { batch in
                    for (link, zone) in dangling { batch.delete(link, in: zone) }
                }
            } catch {
                database.log("links of a deleted value not deleted: \(error)")
            }
        }

        /// The ids of each value of type `name` in `zone` that this context drafted, or whose links it drafted, so a query
        /// reads it here rather than in the database. Reading them observes the drafts and the database's revision.
        private func draftedIDs(of name: String, in zone: Server.Zone) -> Set<Row.ID> {
            _ = revision
            let linkType: String = String(describing: Relationship.Reference.self)
            var ids: Set<Row.ID> = []
            for (id, draft) in drafts where id.zone == zone {
                if id.type == name {
                    ids.insert(id)
                } else if id.type == linkType, let link = (draft.ours ?? draft.base).flatMap({ try? $0.decode(Relationship.Reference.self) }) {
                    for end in [link.source, link.target] where end.type == name {
                        if let value = JSONRepresentation(text: end.id) { ids.insert(Row.ID(type: name, id: value, zone: zone)) }
                    }
                }
            }
            return ids
        }

        /// The values at `ids` as this context has them that `predicate` accepts, leaving out deleted ones.
        private func draftedValues<T: Codable & Identifiable>(of type: T.Type, at ids: Set<Row.ID>, where predicate: Predicate<T>?, in zone: Server.Zone) throws(Error) -> [T] where T.ID: Codable & Sendable {
            var values: [T] = []
            for id in ids {
                guard let key: T.ID = try? id.id.decode(T.ID.self), let value: T = try fetch(type, id: key, in: zone) else { continue }
                do {
                    if try predicate?.evaluate(value) ?? true { values.append(value) }
                } catch {
                    throw Error(code: SQLITE_ERROR, message: "\(String(describing: predicate)) failed: \(error)")
                }
            }
            return values
        }

        /// Links `target` into the relationship at `keyPath` of `holder`, as the public overloads describe.
        private func insert<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into holder: Holder, at keyPath: PartialKeyPath<Holder>, in zone: Server.Zone
        ) throws(Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let found = try link(target, holder, at: keyPath, in: zone)
            if try fetch(Holder.self, id: holder.id, in: zone) == nil { insert(holder, in: zone) }
            if try fetch(Target.self, id: target.id, in: zone) == nil { insert(target, in: zone) }
            let holderLinks: [Relationship.Reference] = try links(of: Row.ID(type: found.holder.type, id: holder.id, zone: zone))
            // Linked already, so it keeps its timestamp and its place.
            guard !holderLinks.contains(where: { $0.id == found.link.id }) else { return }
            // Each side holding one value lets go of the one it held, such as the note's old folder.
            var replaced: [Relationship.Reference] = []
            if found.holderHoldsOne {
                replaced += holderLinks.filter { $0.source == found.holder || $0.target == found.holder }
            }
            if found.targetHoldsOne {
                replaced += try links(of: Row.ID(type: found.target.type, id: target.id, zone: zone)).filter { $0.source == found.target || $0.target == found.target }
            }
            for old in replaced {
                draft(of: Relationship.Reference.self, id: old.id, in: zone).ours = nil
            }
            insert(found.link, in: zone)
        }

        /// The link joining `holder` to `target` through the relationship at `keyPath`, from the side without `from:` to
        /// the other, each end's path, and whether each side holds one value.
        ///
        /// The property is found where `JSONRepresentation.Path(keyPath:)` finds it, such as `$._tags` for
        /// `\Note.tags`, and its pairing in `relationships`.
        ///
        /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when `keyPath` is not a relationship to `Target`, or the link
        ///   would join a value to itself through one property.
        private func link<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, _ holder: Holder, at keyPath: PartialKeyPath<Holder>, in zone: Server.Zone
        ) throws(Error) -> (link: Relationship.Reference, holder: Relationship.Reference.Path, target: Relationship.Reference.Path, holderHoldsOne: Bool, targetHoldsOne: Bool)
        where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let holderType: String = String(describing: Holder.self), targetType: String = String(describing: Target.self)
            guard let path = JSONRepresentation.Path(keyPath: keyPath), path.count == 1, case .key(let key)? = path.first, key.hasPrefix("_"),
                  let relationship = relationships["\(holderType).\(key.dropFirst())"], relationship.target == targetType else {
                throw Error(code: SQLITE_MISUSE, message: "\(keyPath) is not a @Reference or @References property pointing at \(targetType).")
            }
            let near = Relationship.Reference.Path(type: holderType, path: String(key.dropFirst()), id: JSONRepresentation(identifier: holder.id))
            let far = Relationship.Reference.Path(type: targetType, path: relationship.inverse, id: JSONRepresentation(identifier: target.id))
            guard near != far else {
                throw Error(code: SQLITE_MISUSE, message: "\(near.name) cannot link a value to itself.")
            }
            let holdsMany: Bool = keyPath is KeyPath<Holder, [Reference<Target>]>
            return (
                link: relationship.isSource ? Relationship.Reference(source: near, target: far) : Relationship.Reference(source: far, target: near),
                holder: near,
                target: far,
                holderHoldsOne: !holdsMany,
                targetHoldsOne: relationship.kind == .oneToOne || (relationship.kind == .oneToMany && holdsMany)
            )
        }

        /// Every link touching the value `id`, from its own properties or as a pointer's target: its saved links as its
        /// drafted links change them.
        func links(of id: Row.ID) throws(Error) -> [Relationship.Reference] {
            let type: String = String(describing: Relationship.Reference.self)
            var saved: [Relationship.Reference] = try database.linkInfo(for: id)[.links] as? [Relationship.Reference] ?? []
            // A pointer's target has no property naming the link, so it is found by the target's path alone.
            let pointed = JSONRepresentation(identifier: Relationship.Reference.Path(type: id.type, path: nil, id: id.id))
            for row in try database.rows(of: type, where: .comparison(["target"], .equal, pointed), in: id.zone) {
                if let link = row.json.flatMap({ try? JSONDecoder().decode(Relationship.Reference.self, from: $0) }) { saved.append(link) }
            }
            var links: [Relationship.Reference] = saved.filter { drafts[Row.ID(type: type, id: $0.id, zone: id.zone)] == nil }
            for (key, draft) in drafts where key.type == type && key.zone == id.zone {
                guard let link = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }),
                      [link.source, link.target].contains(where: { $0.type == id.type && $0.id == id.id.text }) else { continue }
                links.append(link)
            }
            return links
        }

        /// The draft of the value of `type` with `id` in `zone`, opened from its saved value as `type` decodes and
        /// encodes it, so a value inserted unchanged equals its base.
        private func draft<T: Codable & Identifiable>(of type: T.Type, id: T.ID, in zone: Server.Zone) -> Draft where T.ID: Codable & Sendable {
            let identifier = Row.ID(type: String(describing: type), id: id, zone: zone)
            return draft(for: identifier) { saved in
                database.decode(type, from: saved, id: identifier, userInfo: [:]).flatMap { Row($0, zone: zone).json.flatMap(JSONRepresentation.init(data:)) }
            }
        }

        /// The draft of the value `identifier`, opened from its saved value when there is none yet.
        ///
        /// The base is the saved JSON as `read` gives it, or the saved JSON itself when `read` gives `nil`, as when its
        /// type cannot read it, so deleting it is still a change. A read that fails opens the draft with no base, which
        /// saves ours merged onto whatever is saved then.
        private func draft(for identifier: Row.ID, reading read: (Data) -> JSONRepresentation? = { _ in nil }) -> Draft {
            if let draft: Draft = drafts[identifier] { return draft }
            let saved: Data? = (try? database.rows(where: "id = ?", [identifier.text]))?.first?.json
            let draft = Draft(base: saved.flatMap { read($0) ?? JSONRepresentation(data: $0) })
            drafts[identifier] = draft
            return draft
        }
    }
}

extension Database.Context {
    /// One value's unsaved change: the value as the app changed it, and the saved value it started from.
    @Observable
    final class Draft {
        /// The value as the app changed it, or `nil` when deleted.
        var ours: JSONRepresentation?
        /// The saved value when the draft opened, or `nil` when there was none.
        var base: JSONRepresentation?

        /// A draft of `base`, unchanged.
        init(base: JSONRepresentation?) {
            self.ours = base
            self.base = base
        }
    }
}

extension Database.Context where Server.Zone: ExpressibleByNilLiteral {
    /// Opens or replaces the draft of `value` in the default zone.
    public func insert<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        insert(value, in: nil)
    }

    /// Deletes the value of `type` with `id` from the default zone, and returns it as it was.
    @discardableResult
    public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Database.Error) -> T? where T.ID: Codable & Sendable {
        try delete(type, id: id, in: nil)
    }

    /// Deletes `value` from the default zone, and returns it as it was.
    @discardableResult
    public func delete<T: Codable & Identifiable>(_ value: T) throws(Database.Error) -> T? where T.ID: Codable & Sendable {
        try delete(value, in: nil)
    }

    /// The draft or saved value of `type` with `id` in the default zone.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Database.Error) -> T? where T.ID: Codable & Sendable {
        try fetch(type, id: id, in: nil)
    }

    /// The values of `type` in the default zone that `predicate` accepts, sorted and sliced, as this context has them.
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = [], offset: Int = 0, limit: Int? = nil
    ) throws(Database.Error) -> [T] where T.ID: Codable & Sendable {
        try fetch(type, where: predicate, sortBy: sortBy, offset: offset, limit: limit, in: nil)
    }

    /// How many values of `type` in the default zone `predicate` accepts, as this context has them.
    public func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil) throws(Database.Error) -> Int where T.ID: Codable & Sendable {
        try count(type, where: predicate, in: nil)
    }

    /// Links `target` into the relationship at `keyPath` of `holder` in the default zone.
    public func insert<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
        _ target: Target, into holder: Holder, at keyPath: KeyPath<Holder, [Reference<Target>]>
    ) throws(Database.Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try insert(target, into: holder, at: keyPath, in: nil)
    }

    /// Links `target` into the `@Reference` property at `keyPath` of `holder` in the default zone.
    public func insert<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
        _ target: Target, into holder: Holder, at keyPath: KeyPath<Holder, Reference<Target>?>
    ) throws(Database.Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try insert(target, into: holder, at: keyPath, in: nil)
    }

    /// Unlinks `target` from the `@References` property at `keyPath` of `holder` in the default zone.
    public func remove<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
        _ target: Target, from holder: Holder, at keyPath: KeyPath<Holder, [Reference<Target>]>
    ) throws(Database.Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try remove(target, from: holder, at: keyPath, in: nil)
    }

    /// Unlinks `target` from the `@Reference` property at `keyPath` of `holder` in the default zone.
    public func remove<Holder: Codable & Identifiable, Target: Codable & Identifiable>(
        _ target: Target, from holder: Holder, at keyPath: KeyPath<Holder, Reference<Target>?>
    ) throws(Database.Error) where Holder.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        try remove(target, from: holder, at: keyPath, in: nil)
    }
}
