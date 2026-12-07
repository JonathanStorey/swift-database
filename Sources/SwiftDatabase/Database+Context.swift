import CSQLite
public import Foundation
public import Observation
import Synchronization
import Versioning

extension Database {
    /// Where the app edits values before saving them, as `ModelContext` is in SwiftData.
    ///
    /// Each change is a draft until `save()`, which writes every draft in one transaction, merged onto whatever was
    /// saved since the draft opened. Reads see the drafts first, then the database, so a view shows the edit as it is
    /// made. Background work keeps using the `Sendable` database itself.
    ///
    /// ```swift
    /// let context = database.mainContext   // or LocalDatabase.Context(database, zone: "work")
    /// var note = try context.fetch(Note.self, id: id) ?? Note(id: id)
    /// note.title = "Groceries"
    /// context.insert(note)
    /// try context.save()
    /// ```
    @MainActor @Observable
    public final class Context {
        /// The database this context reads from and saves into, as `ModelContext.container`.
        public let database: Database
        /// The zone every read and change goes to, such as the shared zone a view is showing.
        ///
        /// Changing it keeps every draft, so `hasChanges`, `save()` and `rollback()` still cover the drafts of each
        /// zone this context worked in. A view reading the context refreshes when it changes.
        public var zone: Server.Zone
        /// Each `@Reference` and `@References` property paired with its other side, keyed by path, such as
        /// `"Note.tags"`.
        let relationships: [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule, isSource: Bool)]
        /// The draft of each value this context changed since it last saved or rolled back.
        var drafts: [Snapshot.ID: Draft] = [:]
        /// How many transactions the database has committed since this context began following it. Every read of a
        /// saved value reads it, so a view showing one refreshes when the database changes.
        var revision: Int = 0
        /// Hands each committed transaction to the task following the database, until this context is released, and
        /// `nil` once `refresh()` has synced, behind every transaction committed before it.
        private let transactions: AsyncStream<Transaction?>.Continuation
        /// Each `refresh()` waiting for the context to follow everything its sync committed.
        @ObservationIgnored private var refreshes: [CheckedContinuation<Void, Never>] = []
        /// Keeps the database's handler that yields to `transactions`.
        private let observer: Observer

        /// A context on `database` working in `zone`, following each transaction the database commits from then on.
        ///
        /// Views usually share `database.mainContext`. Make another for drafts kept apart from it, such as an editor
        /// whose changes are saved or dropped together.
        public init(_ database: Database, zone: Server.Zone = Server.defaultZone) {
            // `Database.init` already refused relationships that do not pair, so this cannot throw.
            relationships = try! database.schemas.relationships()
            self.database = database
            self.zone = zone
            let (stream, transactions) = AsyncStream<Transaction?>.makeStream()
            self.transactions = transactions
            observer = database.observe { transactions.yield($0) }
            // Started on the main actor, in order, and ended by `deinit`, which finishes the stream.
            Task { [weak self] in
                for await transaction in stream {
                    guard let self else { return }
                    if let transaction {
                        follow(transaction)
                    } else {
                        // Every transaction before the marker is followed, so each waiting refresh is done.
                        let finished: [CheckedContinuation<Void, Never>] = refreshes
                        refreshes = []
                        for refresh in finished { refresh.resume() }
                    }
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
        /// context.insert(note)
        /// ```
        ///
        /// - Precondition: `value` encodes as a JSON object.
        public func insert<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
            draft(of: T.self, id: value.id).ours = Snapshot(value, zone: zone).json.flatMap(JSONRepresentation.init(data:))
        }

        /// Deletes the value of `type` with `id` from `zone` with every reference touching it, follows each `.cascade`,
        /// and returns the value as it was, or `nil` when there was none or `type` cannot read it.
        ///
        /// Every value the deletion reaches is found before anything changes. A reference is deleted from either end,
        /// which is what `.nullify` means, and a `.cascade` property deletes its targets the same way, each by its own
        /// rules.
        ///
        /// ```swift
        /// try context.delete(Folder.self, id: id)   // its notes cascade, and every reference of each goes
        /// ```
        ///
        /// - Throws: `DatabaseError.deleteDenied`, changing nothing, when a `.deny` property of any value
        ///   the deletion reaches still holds a target.
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) -> T? where T.ID: Codable & Sendable {
            let value: T? = try fetch(type, id: id)
            let identifier = Snapshot.ID(type: String(describing: type), id: id, zone: zone)
            // Each value to delete, in the order the cascade reaches it, and every reference touching one, by id.
            var deleted: [Snapshot.ID] = [identifier]
            var references: [UUID: Relationship.Reference] = [:]
            var index: Int = 0
            while index < deleted.count {
                let current: Snapshot.ID = deleted[index]
                index += 1
                for reference in try self.references(of: current) {
                    references[reference.id] = reference
                    let isSource: Bool = reference.source.type == current.type && reference.source.id == current.id.text
                    let (near, far) = isSource ? (reference.source, reference.target) : (reference.target, reference.source)
                    // A one-sided reference's target has no property, so its side of the reference only nullifies.
                    switch near.path.flatMap({ relationships["\(near.type).\($0)"]?.deleteRule }) ?? .nullify {
                    case .nullify:
                        break
                    case .deny:
                        throw .deleteDenied("\(near.name) still holds \(far.type) \(far.id), so \(near.type) \(current.id.text) cannot be deleted.")
                    case .cascade:
                        guard let id = JSONRepresentation(text: far.id) else { continue }
                        let target = Snapshot.ID(type: far.type, id: id, zone: zone)
                        if !deleted.contains(target) { deleted.append(target) }
                    }
                }
            }
            draft(of: type, id: id).ours = nil
            for other in deleted.dropFirst() {
                draft(for: other).ours = nil
            }
            for reference in references.values {
                draft(for: Snapshot.ID(type: String(describing: Relationship.Reference.self), id: reference.id, zone: zone)).ours = nil
            }
            return value
        }

        /// Deletes `value` from `zone`, and returns it as it was, or `nil` when there was none.
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ value: T) throws(Error) -> T? where T.ID: Codable & Sendable {
            try delete(T.self, id: value.id)
        }

        /// The draft of the value of `type` with `id` in `zone`, or else its saved value, decoded as `Database.fetch`
        /// decodes it, or `nil` when it was deleted, there is none, or `type` cannot read it.
        ///
        /// Each `@Reference` and `@References` property holds the value's references as this context has them, unsaved
        /// references included.
        public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) -> T? where T.ID: Codable & Sendable {
            try fetch(type, id: id, in: zone)
        }

        /// The value `reference` points at, as this context has it, or `nil` when `reference` is `nil` or its target
        /// was deleted.
        ///
        /// It is read from the zone of the value holding `reference`, since references never cross zones, whatever
        /// `zone` is now, or from `zone` for a reference that was not fetched.
        ///
        /// ```swift
        /// let folder: Folder? = try context.fetch(note.folder)
        /// ```
        public func fetch<T: Codable & Identifiable>(_ reference: Reference<T>?) throws(Error) -> T? where T.ID: Codable & Sendable {
            guard let reference else { return nil }
            return try fetch(T.self, id: reference.id, in: reference.zone.flatMap { try? $0.decode(Server.Zone.self) } ?? zone)
        }

        /// The values `references` point at, as this context has them, in their order, leaving out any deleted one.
        ///
        /// They are read from the zone of the value holding `references`, as `fetch(_:)` reads one reference.
        ///
        /// ```swift
        /// let tags: [Tag] = try context.fetch(note.tags)
        /// ```
        public func fetch<T: Codable & Identifiable>(_ references: References<T>) throws(Error) -> [T] where T.ID: Codable & Sendable {
            let zone: Server.Zone = references.zone.flatMap { try? $0.decode(Server.Zone.self) } ?? self.zone
            var values: [T] = []
            for reference in references {
                if let value: T = try fetch(T.self, id: reference.id, in: zone) { values.append(value) }
            }
            return values
        }

        /// `value` as this context has it now: its draft, else its saved value, or `nil` when it was deleted.
        ///
        /// It reads and never writes, so a draft stays a draft, and `rollback()` is what drops one. It reads from
        /// `zone`, since a value does not know the zone it came from.
        ///
        /// ```swift
        /// note = try context.refresh(note) ?? note
        /// ```
        public func refresh<T: Codable & Identifiable>(_ value: T) throws(Error) -> T? where T.ID: Codable & Sendable {
            try fetch(T.self, id: value.id)
        }

        /// Syncs the database, then returns once this context shows everything the sync brought in, as
        /// `.refreshable` wants.
        ///
        /// Drafts are neither saved nor dropped: each is rebased onto what arrived, as a change from elsewhere always
        /// rebases it. A sync already running is joined. A database that never syncs, such as a `LocalDatabase`,
        /// returns once the context has followed what was already committed.
        ///
        /// ```swift
        /// List(notes) { … }
        ///     .refreshable { try? await context.refresh() }
        /// ```
        ///
        /// - Throws: What `Database.sync()` throws, such as `.server` with the server's own error when it cannot be
        ///   reached.
        public func refresh() async throws(Error) {
            try await database.sync()
            await withCheckedContinuation { (refresh: CheckedContinuation<Void, Never>) in
                refreshes.append(refresh)
                // The delivery queue is serial, so the marker follows every transaction committed before it.
                database.delivery.async { [transactions] in transactions.yield(nil) }
            }
        }

        /// The value of `type` with `id` in `zone`, as `fetch(_:id:)` describes.
        private func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(type: String(describing: type), id: id, zone: zone)
            _ = revision
            let json: Data?
            if let draft: Draft = drafts[identifier] {
                json = draft.ours.map { Data($0.description.utf8) }
            } else {
                json = try database.rows(where: "id = ?", [identifier.text]).first?.json
            }
            guard let json else { return nil }
            let found: [Relationship.Reference] = try references(of: identifier)
            return database.decode(type, from: json, id: identifier, userInfo: [.references: found, .holder: identifier.id, .zone: JSONRepresentation(identifier: identifier.zone)])
        }

        /// Adds `target` to the relationship at `keyPath` of `source`, from either side, as setting it in SwiftData
        /// does.
        ///
        /// ```swift
        /// try context.insert(note, into: folder, at: \.notes)
        /// try context.insert(tag, into: note, at: \.tags)
        /// ```
        ///
        /// A side holding one value holds only the new one, so adding a note to a folder takes it out of its old
        /// folder. A reference already there keeps its place, so order never shuffles. A source or target this context
        /// has no value for is inserted, so a new folder and a new note are related in one call.
        ///
        /// - Throws: `DatabaseError.schema` when `keyPath` is not a `@References` property pointing at
        ///   `Target`, or relates a value to itself through one property.
        public func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, References<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: source, at: keyPath as PartialKeyPath<Source>)
        }

        /// Sets the `@Reference` property at `keyPath` of `source` to `target`, replacing what it held.
        public func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Reference<Target>?>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: source, at: keyPath as PartialKeyPath<Source>)
        }

        /// Removes `target` from the `@References` property at `keyPath` of `source`. Both values stay.
        ///
        /// ```swift
        /// try context.remove(tag, from: note, at: \.tags)
        /// ```
        public func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, References<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            draft(of: Relationship.Reference.self, id: try reference(target, source, at: keyPath).reference.id).ours = nil
        }

        /// Removes `target` from the `@Reference` property at `keyPath` of `source`. Both values stay.
        public func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Reference<Target>?>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            draft(of: Relationship.Reference.self, id: try reference(target, source, at: keyPath).reference.id).ours = nil
        }

        /// The values of `type` in `zone` that `predicate` accepts, sorted by `sortBy`, past the first `offset`, and at
        /// most `limit` of them, as this context has them, as `ModelContext.fetch(_:)`.
        ///
        /// The answer is exactly what `Database.fetch` would give if every draft were saved: the database answers for
        /// every value this context has not touched, and each drafted value, or value with a drafted reference, is read
        /// from the context and tested in Swift. A view reading it refreshes when a draft or the database changes.
        ///
        /// ```swift
        /// let notes: [Note] = try context.fetch(Note.self, where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)])
        /// ```
        public func fetch<T: Codable & Identifiable>(
            _ type: T.Type, where predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = [], offset: Int = 0, limit: Int? = nil
        ) throws(Error) -> [T] where T.ID: Codable & Sendable {
            let drafted: Set<Snapshot.ID> = draftedIDs(of: String(describing: type))
            var values: [T] = try database.fetch(type, where: predicate, sortBy: sortBy, offset: 0, limit: limit.map { $0 + offset }, excluding: drafted, in: zone)
            guard !drafted.isEmpty else { return Array(values.dropFirst(offset)) }
            values += try draftedValues(of: type, at: drafted, where: predicate)
            // In id order first, so values that sort the same keep it, as the database's do.
            values = values
                .sorted { Snapshot.ID(type: String(describing: type), id: $0.id, zone: zone).text < Snapshot.ID(type: String(describing: type), id: $1.id, zone: zone).text }
                .sorted(using: sortBy)
            return Array(values.dropFirst(offset).prefix(limit ?? .max))
        }

        /// How many values of `type` in `zone` `predicate` accepts, as this context has them, as
        /// `ModelContext.fetchCount(_:)`.
        ///
        /// ```swift
        /// let archived: Int = try context.count(Note.self, where: #Predicate { $0.isArchived })
        /// ```
        public func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil) throws(Error) -> Int where T.ID: Codable & Sendable {
            let drafted: Set<Snapshot.ID> = draftedIDs(of: String(describing: type))
            return try database.count(type, where: predicate, excluding: drafted, in: zone) + draftedValues(of: type, at: drafted, where: predicate).count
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
                return .editing(Snapshot(id: id, json: draft.ours.map { Data($0.description.utf8) }, tag: nil), base: draft.base)
            }
            try database.apply(changes)
            drafts = [:]
        }

        /// Discards every draft, references included, so reads show the saved values again, as
        /// `ModelContext.rollback()`.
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
        /// an edit is merged onto it as `save()` would merge it, and an edit of a value deleted elsewhere is kept, to
        /// be saved as new. A value deleted by anyone leaves its references behind, since a sync never cascades, so
        /// this context deletes them, as its own change to send, and drops any draft of them.
        func follow(_ transaction: Transaction) {
            revision += 1
            let referenceType: String = String(describing: Relationship.Reference.self)
            var dangling: [(reference: Relationship.Reference, zone: Server.Zone)] = []
            for id in transaction.ids {
                guard let rows: [Snapshot] = try? database.rows(where: "id = ?", [id.text]) else { continue }
                let saved: JSONRepresentation? = rows.first?.json.flatMap(JSONRepresentation.init(data:))
                if let draft: Draft = drafts[id], draft.base != saved {
                    if draft.ours == draft.base {
                        draft.ours = saved
                    } else if let ours: JSONRepresentation = draft.ours, let saved {
                        draft.ours = database.merging(ours, from: draft.base, onto: saved, type: id.type) ?? ours
                    }
                    draft.base = saved
                }
                if saved == nil, id.type != referenceType, let references: [Relationship.Reference] = try? self.references(of: id) {
                    dangling += references.map { (reference: $0, zone: id.zone) }
                }
            }
            guard !dangling.isEmpty else { return }
            for (reference, zone) in dangling {
                drafts[Snapshot.ID(type: referenceType, id: reference.id, zone: zone)] = nil
            }
            do {
                try database.transaction { batch in
                    for (reference, zone) in dangling { batch.delete(reference, in: zone) }
                }
            } catch {
                database.log("references of a deleted value not deleted: \(error)")
            }
        }

        /// The ids of each value of type `name` in `zone` that this context drafted, or whose references it drafted, so
        /// a query reads it here rather than in the database. Reading them observes the drafts and the database's
        /// revision.
        private func draftedIDs(of name: String) -> Set<Snapshot.ID> {
            _ = revision
            let referenceType: String = String(describing: Relationship.Reference.self)
            var ids: Set<Snapshot.ID> = []
            for (id, draft) in drafts where id.zone == zone {
                if id.type == name {
                    ids.insert(id)
                } else if id.type == referenceType, let reference = (draft.ours ?? draft.base).flatMap({ try? $0.decode(Relationship.Reference.self) }) {
                    for end in [reference.source, reference.target] where end.type == name {
                        if let value = JSONRepresentation(text: end.id) { ids.insert(Snapshot.ID(type: name, id: value, zone: zone)) }
                    }
                }
            }
            return ids
        }

        /// The values at `ids` as this context has them that `predicate` accepts, leaving out deleted ones.
        private func draftedValues<T: Codable & Identifiable>(of type: T.Type, at ids: Set<Snapshot.ID>, where predicate: Predicate<T>?) throws(Error) -> [T] where T.ID: Codable & Sendable {
            var values: [T] = []
            for id in ids {
                guard let key: T.ID = try? id.id.decode(T.ID.self), let value: T = try fetch(type, id: key) else { continue }
                do {
                    if try predicate?.evaluate(value) ?? true { values.append(value) }
                } catch {
                    throw .predicate(error)
                }
            }
            return values
        }

        /// Adds `target` to the relationship at `keyPath` of `source`, as the public overloads describe.
        private func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: PartialKeyPath<Source>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let found = try reference(target, source, at: keyPath)
            if try fetch(Source.self, id: source.id) == nil { insert(source) }
            if try fetch(Target.self, id: target.id) == nil { insert(target) }
            let sourceReferences: [Relationship.Reference] = try references(of: Snapshot.ID(type: found.sourcePath.type, id: source.id, zone: zone))
            // Added already, so it keeps its timestamp and its place.
            guard !sourceReferences.contains(where: { $0.id == found.reference.id }) else { return }
            // Each side holding one value lets go of the one it held, such as the note's old folder.
            var replaced: [Relationship.Reference] = []
            if found.sourceHoldsOne {
                replaced += sourceReferences.filter { $0.source == found.sourcePath || $0.target == found.sourcePath }
            }
            if found.targetHoldsOne {
                replaced += try references(of: Snapshot.ID(type: found.targetPath.type, id: target.id, zone: zone)).filter { $0.source == found.targetPath || $0.target == found.targetPath }
            }
            for old in replaced {
                draft(of: Relationship.Reference.self, id: old.id).ours = nil
            }
            insert(found.reference)
        }

        /// The reference joining `source` to `target` through the relationship at `keyPath`, from the side without
        /// `from:` to the other, each end's path, and whether each side holds one value.
        ///
        /// The property is found where `JSONRepresentation.Path(keyPath:)` finds it, such as `$._tags` for
        /// `\Note.tags`, and its pairing in `relationships`.
        ///
        /// - Throws: `DatabaseError.schema` when `keyPath` is not a relationship to `Target`, or the reference
        ///   would join a value to itself through one property.
        private func reference<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, _ source: Source, at keyPath: PartialKeyPath<Source>
        ) throws(Error) -> (reference: Relationship.Reference, sourcePath: Relationship.Reference.Path, targetPath: Relationship.Reference.Path, sourceHoldsOne: Bool, targetHoldsOne: Bool)
        where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            let sourceType: String = String(describing: Source.self), targetType: String = String(describing: Target.self)
            guard let path = JSONRepresentation.Path(keyPath: keyPath), path.count == 1, case .key(let key)? = path.first, key.hasPrefix("_"),
                  let relationship = relationships["\(sourceType).\(key.dropFirst())"], relationship.target == targetType else {
                throw .schema("\(keyPath) is not a @Reference or @References property pointing at \(targetType).")
            }
            let near = Relationship.Reference.Path(type: sourceType, path: String(key.dropFirst()), id: JSONRepresentation(identifier: source.id))
            let far = Relationship.Reference.Path(type: targetType, path: relationship.inverse, id: JSONRepresentation(identifier: target.id))
            guard near != far else {
                throw .schema("\(near.name) cannot relate a value to itself.")
            }
            let holdsMany: Bool = keyPath is KeyPath<Source, References<Target>>
            return (
                reference: relationship.isSource ? Relationship.Reference(source: near, target: far) : Relationship.Reference(source: far, target: near),
                sourcePath: near,
                targetPath: far,
                sourceHoldsOne: !holdsMany,
                targetHoldsOne: relationship.kind == .oneToOne || (relationship.kind == .oneToMany && holdsMany)
            )
        }

        /// Every reference touching the value `id`, from its own properties or as a one-sided reference's target: its
        /// saved references as its drafted references change them.
        func references(of id: Snapshot.ID) throws(Error) -> [Relationship.Reference] {
            let type: String = String(describing: Relationship.Reference.self)
            var saved: [Relationship.Reference] = try database.referenceInfo(for: id)[.references] as? [Relationship.Reference] ?? []
            // A one-sided reference's target has no property naming the reference, so it is found by the target's path
            // alone.
            let pointed = JSONRepresentation(identifier: Relationship.Reference.Path(type: id.type, path: nil, id: id.id))
            for row in try database.rows(of: type, where: .comparison(["target"], .equal, pointed), in: id.zone) {
                if let reference = row.json.flatMap({ try? JSONDecoder().decode(Relationship.Reference.self, from: $0) }) { saved.append(reference) }
            }
            var references: [Relationship.Reference] = saved.filter { drafts[Snapshot.ID(type: type, id: $0.id, zone: id.zone)] == nil }
            for (key, draft) in drafts where key.type == type && key.zone == id.zone {
                guard let reference = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }),
                      [reference.source, reference.target].contains(where: { $0.type == id.type && $0.id == id.id.text }) else { continue }
                references.append(reference)
            }
            return references
        }

        /// The draft of the value of `type` with `id` in `zone`, opened from its saved value as `type` decodes and
        /// encodes it, so a value inserted unchanged equals its base.
        private func draft<T: Codable & Identifiable>(of type: T.Type, id: T.ID) -> Draft where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(type: String(describing: type), id: id, zone: zone)
            return draft(for: identifier) { saved in
                database.decode(type, from: saved, id: identifier, userInfo: [:]).flatMap { Snapshot($0, zone: zone).json.flatMap(JSONRepresentation.init(data:)) }
            }
        }

        /// The draft of the value `identifier`, opened from its saved value when there is none yet.
        ///
        /// The base is the saved JSON as `read` gives it, or the saved JSON itself when `read` gives `nil`, as when its
        /// type cannot read it, so deleting it is still a change. A read that fails opens the draft with no base, which
        /// saves ours merged onto whatever is saved then.
        private func draft(for identifier: Snapshot.ID, reading read: (Data) -> JSONRepresentation? = { _ in nil }) -> Draft {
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

extension Database {
    /// The context views share, as `ModelContainer.mainContext`: made on first use in `Server.defaultZone`, and kept as
    /// long as the database.
    ///
    /// ```swift
    /// WindowGroup { NoteList().environment(database.mainContext) }
    /// ```
    @MainActor public var mainContext: Context {
        _mainContext.withLock { context in
            if let context { return context }
            let made = Context(self)
            context = made
            return made
        }
    }
}
