import CSQLite
public import Foundation
public import Observation
import Synchronization
import Versioning
#if os(iOS) || os(tvOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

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
        /// When this context saves on its own, or `nil` to save only when `save()` is called, as `ModelContext`'s
        /// `autosaveEnabled` does in SwiftData, though more quietly: no context autosaves unless asked, except
        /// `mainContext`, which saves `.whenInactive`.
        ///
        /// ```swift
        /// context.autosave = .whenIdle(for: .seconds(5))   // after a pause in editing, and on the way out
        /// ```
        ///
        /// `save()` and `rollback()` cancel a pending autosave. An autosave that fails keeps every draft and logs the
        /// error, and the next one tries again. An app that must hear a failure calls `save()` itself.
        public var autosave: AutosaveStrategy? {
            didSet { autosaveTask?.cancel() }
        }
        /// Each `@Reference` and `@References` property paired with its other side, keyed by path, such as
        /// `"Note.tags"`.
        let relationships: [String: Relationship.Pairing]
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
        /// The wait before a `.whenIdle` autosave, restarted by each change.
        @ObservationIgnored private var autosaveTask: Task<Void, Never>?
        /// The observers of the app becoming inactive, removed as this context is released.
        @ObservationIgnored nonisolated(unsafe) private var deactivations: [any NSObjectProtocol] = []

        /// A context on `database` working in `zone`, saving as `autosave` says, following each transaction the
        /// database commits from then on.
        ///
        /// Views usually share `database.mainContext`. Make another for drafts kept apart from it, such as an editor
        /// whose changes are saved or dropped together, which is why a context made here never autosaves unless asked.
        public init(_ database: Database, zone: Server.Zone = Server.defaultZone, autosave: AutosaveStrategy? = nil) {
            // `Database.init` already refused relationships that do not pair, so this cannot throw.
            relationships = try! database.schemas.relationships()
            self.database = database
            self.zone = zone
            self.autosave = autosave
            let (stream, transactions) = AsyncStream<Transaction?>.makeStream()
            self.transactions = transactions
            observer = database.observe { transactions.yield($0) }
            // Started on the main actor, in order, and ended by `deinit`, which finishes the stream.
            Task { [weak self] in
                for await transaction in stream {
                    guard let self else { return }
                    if let transaction {
                        mergeChanges(from: transaction)
                    } else {
                        // Every transaction before the marker is followed, so each waiting refresh is done.
                        let finished: [CheckedContinuation<Void, Never>] = refreshes
                        refreshes = []
                        for refresh in finished { refresh.resume() }
                    }
                }
            }
            // The app stopping being active: a window losing focus, the app switcher, another app or quitting. A
            // scene's phase misses the app switcher and every case on the Mac, so the system's own notifications are
            // read instead. Elsewhere, such as on Linux, there are none.
            #if os(iOS) || os(tvOS) || os(visionOS)
            let names: [Notification.Name] = [UIScene.willDeactivateNotification]
            #elseif os(macOS)
            let names: [Notification.Name] = [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification]
            #else
            let names: [Notification.Name] = []
            #endif
            deactivations = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if self?.autosave != nil { self?.saveAutomatically() } }
                }
            }
        }

        deinit {
            transactions.finish()
            for deactivation in deactivations { NotificationCenter.default.removeObserver(deactivation) }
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
            insert(value, in: zone)
        }

        /// Opens or replaces the draft of `value` in `zone`, as `insert(_:)` does in this context's `zone`.
        func insert<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            draft(of: T.self, id: value.id, in: zone).ours = Snapshot(value, zone: zone).json.flatMap(JSONRepresentation.init(data:))
        }

        /// Deletes the value of `type` with `id` from `zone` with every reference touching it, follows each delete rule,
        /// and returns the value as it was, or `nil` when there was none or `type` cannot read it.
        ///
        /// Every value the deletion reaches is found before anything changes, against this context's drafts. A
        /// reference is deleted from either end, which is all `.nullify` does, a `.cascade` property deletes its
        /// targets, and a `.deleteOrphans` property deletes each target nothing else still refers to, each by its own
        /// rules. `Batch.delete(_:in:)` deletes the same values.
        ///
        /// ```swift
        /// try context.delete(Folder.self, id: id)   // its notes cascade, and every reference of each goes
        /// ```
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Error) -> T? where T.ID: Codable & Sendable {
            try delete(type, id: id, in: zone)
        }

        /// Deletes the value of `type` with `id` from `zone`, as `delete(_:id:)` does in this context's `zone`.
        @discardableResult
        func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            let value: T? = try fetch(type, id: id, in: zone)
            let deletion = try Database.deletion(of: Snapshot.ID(type, id: id, zone: zone), following: relationships) { (id) throws(Error) in
                try references(of: id)
            }
            draft(of: type, id: id, in: zone).ours = nil
            for other in deletion.values.dropFirst() {
                draft(for: other).ours = nil
            }
            for reference in deletion.references {
                draft(for: Snapshot.ID(Relationship.Reference.self, id: reference.id, zone: zone)).ours = nil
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

        /// The value `reference` points at, as this context has it now, or `nil` when it holds none or its target was
        /// deleted.
        ///
        /// It is read afresh, as `fetch(_:)` reads a list, so a folder set anywhere since `reference` was read shows.
        /// `nil` itself, read from no property, points at nothing.
        ///
        /// ```swift
        /// let folder: Folder? = try context.fetch(note.folder)
        /// ```
        public func fetch<T: Codable & Identifiable>(_ reference: Reference<T>) throws(Error) -> T? where T.ID: Codable & Sendable {
            guard reference.references.source != nil else { return nil }
            return try fetch(reference.references).last
        }

        /// The values `references` point at, as this context has them now, in the order they were added, leaving out any
        /// deleted one.
        ///
        /// They are read afresh, drafts included, from the value holding `references` in the zone it was fetched from,
        /// or in `zone` for a value made in code, so a reference added or removed anywhere since `references` was read
        /// shows.
        ///
        /// ```swift
        /// let tags: [Tag] = try context.fetch(note.tags)
        /// ```
        ///
        /// - Throws: `DatabaseError.schema` when `references` were read from no property pointing at `T`.
        public func fetch<T: Codable & Identifiable>(_ references: References<T>) throws(Error) -> [T] where T.ID: Codable & Sendable {
            _ = revision
            let id: Snapshot.ID = try id(of: references)
            guard let source: Relationship.Reference.Path = references.source else { return [] }
            // Every reference naming the property at one end, in the order they were added, as decoding fills it.
            let ids: [T.ID] = Array(References<T>(try self.references(of: id), from: source, zone: nil))
            return try fetch(T.self, ids: ids, in: id.zone)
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

        /// The values of `type` with `ids` in `zone`, as `fetch(_:id:)` reads each, in the order of `ids`, leaving out any
        /// this context has none of: three statements, however many there are.
        private func fetch<T: Codable & Identifiable>(_ type: T.Type, ids: [T.ID], in zone: Server.Zone) throws(Error) -> [T] where T.ID: Codable & Sendable {
            _ = revision
            let identifiers: [Snapshot.ID] = ids.map { Snapshot.ID(type, id: $0, zone: zone) }
            // The saved JSON of each value without a draft, read at once.
            let unsaved: [JSONRepresentation] = identifiers.filter { drafts[$0] == nil }.map { .string($0.text) }
            var saved: [Snapshot.ID: Data] = [:]
            if !unsaved.isEmpty {
                for row in try database.rows(where: "id IN (SELECT value FROM json_each(?))", [JSONRepresentation.array(unsaved).text]) {
                    saved[row.id] = row.json
                }
            }
            // Every value's references at once, which decoding sorts out by the holder each names.
            let references: [Relationship.Reference] = try self.references(of: identifiers)
            var values: [T] = []
            for identifier in identifiers {
                let json: Data? = drafts[identifier].map { $0.ours.map { Data($0.description.utf8) } } ?? saved[identifier]
                guard let json else { continue }
                let userInfo: [CodingUserInfoKey: any Sendable] = [.references: references, .holder: identifier.id, .zone: JSONRepresentation(identifier: identifier.zone)]
                if let value: T = database.decode(type, from: json, id: identifier, userInfo: userInfo) { values.append(value) }
            }
            return values
        }

        /// The value of `type` with `id` in `zone`, as `fetch(_:id:)` describes.
        private func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(type, id: id, zone: zone)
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
        /// has no value for, being new or deleted here or elsewhere, is inserted as given, so a new folder and a new
        /// note are related in one call, and a reference brings back a value that was deleted.
        ///
        /// The reference is written in the zone `source` was fetched from, since references never cross zones, or in
        /// `zone` for a value made in code.
        ///
        /// - Throws: `DatabaseError.schema` when `keyPath` is not a `@References` property pointing at
        ///   `Target`, or relates a value to itself through one property.
        public func insert<Source: Codable & Identifiable & Sendable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, References<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: References(source, at: keyPath))
        }

        /// Sets the `@Reference` property at `keyPath` of `source` to `target`, replacing what it held.
        public func insert<Source: Codable & Identifiable & Sendable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Reference<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: References(source, at: keyPath))
        }

        /// Removes `target` from the `@References` property at `keyPath` of `source`, in the zone `source` was
        /// fetched from. Both values stay.
        ///
        /// ```swift
        /// try context.remove(tag, from: note, at: \.tags)
        /// ```
        public func remove<Source: Codable & Identifiable & Sendable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, References<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try remove(target, from: References(source, at: keyPath))
        }

        /// Removes `target` from the `@Reference` property at `keyPath` of `source`. Both values stay.
        public func remove<Source: Codable & Identifiable & Sendable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Reference<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try remove(target, from: References(source, at: keyPath))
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
            try fetch(type, where: predicate, sortBy: sortBy, offset: offset, limit: limit, in: zone)
        }

        /// The values of `type` in `zone` that `predicate` accepts, as this context has them, as
        /// `fetch(_:where:sortBy:offset:limit:)` reads them in this context's `zone`, so a view can show another zone
        /// without moving the context, whose drafts in every zone stay until it saves.
        ///
        /// ```swift
        /// let shared: [Note] = try context.fetch(Note.self, sortBy: [SortDescriptor(\.title)], in: sharedZone)
        /// ```
        public func fetch<T: Codable & Identifiable>(
            _ type: T.Type, where predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = [], offset: Int = 0, limit: Int? = nil, in zone: Server.Zone
        ) throws(Error) -> [T] where T.ID: Codable & Sendable {
            let drafted: Set<Snapshot.ID> = draftedIDs(of: String(describing: type), in: zone)
            var values: [T] = try database.fetch(type, where: predicate, sortBy: sortBy, offset: 0, limit: limit.map { $0 + offset }, excluding: drafted, in: zone)
            guard !drafted.isEmpty else { return Array(values.dropFirst(offset)) }
            values += try draftedValues(of: type, at: drafted, where: predicate)
            // In id order first, so values that sort the same keep it, as the database's do.
            values = values
                .sorted { Snapshot.ID(type, id: $0.id, zone: zone).text < Snapshot.ID(type, id: $1.id, zone: zone).text }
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
            try count(type, where: predicate, in: zone)
        }

        /// How many values of `type` in `zone` `predicate` accepts, as `count(_:where:)` counts them in this context's
        /// `zone`.
        public func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil, in zone: Server.Zone) throws(Error) -> Int where T.ID: Codable & Sendable {
            let drafted: Set<Snapshot.ID> = draftedIDs(of: String(describing: type), in: zone)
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
            autosaveTask?.cancel()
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
            autosaveTask?.cancel()
            drafts = [:]
        }

        /// Saves every draft for `autosave`, logging a failure and keeping the drafts, so the next autosave tries again.
        private func saveAutomatically() {
            guard hasChanges else { return }
            do { try save() } catch {
                database.log("autosave failed, every draft kept: \(error)")
            }
        }

        /// Brings this context up to date with `transaction`, which the database committed, as Core Data's
        /// `mergeChanges(fromContextDidSave:)` brings a context up to date with another's save.
        ///
        /// Each draft of a changed value is rebased onto what is saved now: an untouched draft takes the saved value,
        /// an edit is merged onto it as `save()` would merge it, and an edit of a value deleted elsewhere is kept, to
        /// be saved as new. A drafted reference to a value deleted elsewhere is dropped, unless this context keeps the
        /// value, since the database deletes the saved references of a value a server deletes.
        func mergeChanges(from transaction: Transaction) {
            revision += 1
            let referenceType: String = String(describing: Relationship.Reference.self)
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
                guard saved == nil, id.type != referenceType, drafts[id]?.ours == nil else { continue }
                for (key, draft) in drafts where key.type == referenceType && key.zone == id.zone {
                    guard let reference = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }),
                          [reference.source, reference.target].contains(where: { $0.type == id.type && $0.id == id.id.text }) else { continue }
                    drafts[key] = nil
                }
            }
        }

        /// The ids of each value of type `name` in `zone` that this context drafted, or whose references it drafted, so
        /// a query reads it here rather than in the database. Reading them observes the drafts and the database's
        /// revision.
        private func draftedIDs(of name: String, in zone: Server.Zone) -> Set<Snapshot.ID> {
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
                guard let key: T.ID = try? id.id.decode(T.ID.self), let value: T = try fetch(type, id: key, in: id.zone) else { continue }
                do {
                    if try predicate?.evaluate(value) ?? true { values.append(value) }
                } catch {
                    throw .predicate(error)
                }
            }
            return values
        }

        /// Adds `target` to the property `references` were read from, as the public overloads describe.
        private func insert<Target: Codable & Identifiable>(_ target: Target, into references: References<Target>) throws(Error)
        where Target.ID: Codable & Sendable {
            let sourceID: Snapshot.ID = try id(of: references)
            let zone: Server.Zone = sourceID.zone
            let found = try Database.reference(from: sourceID, at: references.source?.path,
                                               to: Snapshot.ID(Target.self, id: target.id, zone: zone), following: relationships)
            // A value this context has none of, being new or deleted here or elsewhere, comes back as it was read.
            let sourceIsHere: Bool
            if let draft: Draft = drafts[sourceID] { sourceIsHere = draft.ours != nil } else {
                sourceIsHere = try database.rows(where: "id = ?", [sourceID.text]).first?.json != nil
            }
            if !sourceIsHere, let holder = references.holder { draft(for: sourceID).ours = JSONRepresentation(identifier: holder) }
            if try fetch(Target.self, id: target.id, in: zone) == nil { insert(target, in: zone) }
            // Added already, so it keeps its timestamp and its place.
            guard try !self.references(of: sourceID).contains(where: { $0.id == found.reference.id }) else { return }
            // Each side holding one value lets go of the one it held, such as the note's old folder.
            for end in found.replacing {
                for old in try self.references(of: end.value) where old.source == end.path || old.target == end.path {
                    draft(of: Relationship.Reference.self, id: old.id, in: zone).ours = nil
                }
            }
            insert(found.reference, in: zone)
        }

        /// Removes `target` from the property `references` were read from, as the public overloads describe.
        private func remove<Target: Codable & Identifiable>(_ target: Target, from references: References<Target>) throws(Error)
        where Target.ID: Codable & Sendable {
            let sourceID: Snapshot.ID = try id(of: references)
            let found = try Database.reference(from: sourceID, at: references.source?.path,
                                               to: Snapshot.ID(Target.self, id: target.id, zone: sourceID.zone), following: relationships)
            draft(of: Relationship.Reference.self, id: found.reference.id, in: sourceID.zone).ours = nil
        }

        /// The value `references` belong to, in the zone it was fetched from, or in this context's `zone` for one made in
        /// code.
        ///
        /// - Throws: `.schema` when `references` were read from no property pointing at `T`.
        private func id<T: Identifiable>(of references: References<T>) throws(Error) -> Snapshot.ID {
            guard let source = references.source, relationships[source.name]?.target == String(describing: T.self),
                  let id = JSONRepresentation(text: source.id) else {
                throw .schema("\(references.source?.name ?? "These references") is not a @Reference or @References property pointing at \(T.self).")
            }
            return Snapshot.ID(type: source.type, id: id, zone: references.zone.flatMap { try? $0.decode(Server.Zone.self) } ?? zone)
        }

        /// Every reference touching the value `id`, from its own properties or as a one-sided reference's target: its
        /// saved references as its drafted references change them.
        func references(of id: Snapshot.ID) throws(Error) -> [Relationship.Reference] {
            try references(of: [id])
        }

        /// Every reference touching any of `ids`, all in one zone, as `references(of:)` reads one value's.
        func references(of ids: [Snapshot.ID]) throws(Error) -> [Relationship.Reference] {
            guard let zone: Server.Zone = ids.first?.zone else { return [] }
            let type: String = String(describing: Relationship.Reference.self)
            let saved: [Relationship.Reference] = try database.references(of: ids)
            var references: [Relationship.Reference] = saved.filter { drafts[Snapshot.ID(type: type, id: $0.id, zone: zone)] == nil }
            // Each value as a reference's end names it: its type and its id's text.
            let values: Set<[String]> = Set(ids.map { [$0.type, $0.id.text] })
            for (key, draft) in drafts where key.type == type && key.zone == zone {
                guard let reference = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }),
                      [reference.source, reference.target].contains(where: { values.contains([$0.type, $0.id]) }) else { continue }
                references.append(reference)
            }
            return references
        }

        /// The draft of the value of `type` with `id` in `zone`, opened from its saved value as `type` decodes and
        /// encodes it, so a value inserted unchanged equals its base.
        private func draft<T: Codable & Identifiable>(of type: T.Type, id: T.ID, in zone: Server.Zone) -> Draft where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(type, id: id, zone: zone)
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
            // Every change the app makes opens a draft here, so a `.whenIdle` wait restarts here too.
            if case .whenIdle(let duration)? = autosave {
                autosaveTask?.cancel()
                autosaveTask = Task { [weak self] in
                    do { try await Task.sleep(for: duration) } catch { return }
                    self?.saveAutomatically()
                }
            }
            if let draft: Draft = drafts[identifier] { return draft }
            let saved: Data? = (try? database.rows(where: "id = ?", [identifier.text]))?.first?.json
            let draft = Draft(base: saved.flatMap { read($0) ?? JSONRepresentation(data: $0) })
            drafts[identifier] = draft
            return draft
        }
    }
}

extension Database.Context {
    /// When a context saves on its own, as `JSONEncoder.DateEncodingStrategy` says how a date encodes.
    public enum AutosaveStrategy: Hashable, Sendable {
        /// Saves once no change has come for `duration`, so a burst of edits saves once, after the pause, and also
        /// `.whenInactive`, so the last edits before leaving the app are never lost.
        case whenIdle(for: Duration)
        /// Saves when the app stops being active: on iOS, iPadOS, visionOS and tvOS when a window loses focus, such as
        /// for the app switcher, and on macOS when another app becomes active or the app quits. Nowhere else, such as
        /// on Linux.
        case whenInactive
    }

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
    /// The context views share, as `ModelContainer.mainContext`: made on first use in `Server.defaultZone`, saving
    /// `.whenInactive`, and kept as long as the database.
    ///
    /// ```swift
    /// WindowGroup { NoteList().environment(database.mainContext) }
    /// ```
    @MainActor public var mainContext: Context {
        _mainContext.withLock { context in
            if let context { return context }
            let made = Context(self, autosave: .whenInactive)
            context = made
            return made
        }
    }
}

// In the class's own file, since `RecordsContext` is `Sendable`.
extension Database.Context: RecordsContext {
    /// Fetches at most `limit` values, and counts them all only when a full `limit` came back.
    func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>?, sortBy: [SortDescriptor<T>], limit: Int?, zone: (any Sendable)?
    ) throws(DatabaseError) -> (values: [T], count: Int) where T.ID: Codable & Sendable {
        let zone: Server.Zone = try self.zone(zone)
        let values: [T] = try fetch(type, where: predicate, sortBy: sortBy, limit: limit, in: zone)
        guard let limit, values.count == limit else { return (values, values.count) }
        return (values, try count(type, where: predicate, in: zone))
    }

    func insert<T: Codable & Identifiable>(_ value: T, zone: (any Sendable)?) throws(DatabaseError) where T.ID: Codable & Sendable {
        insert(value, in: try self.zone(zone))
    }

    func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone: (any Sendable)?) throws(DatabaseError) where T.ID: Codable & Sendable {
        try delete(type, id: id, in: self.zone(zone))
    }

    /// Removes a reference for each removal, then adds one for each insertion, as `remove(_:from:at:)` and
    /// `insert(_:into:at:)` do, inserting a value this context has none of.
    ///
    /// A reference's place is when it was added, so each insertion is added last, whatever its offset, and a property
    /// holding one replaces what it held.
    func apply<Target: Codable & Identifiable>(_ difference: CollectionDifference<Target>, to references: References<Target>) throws(DatabaseError)
    where Target.ID: Codable & Sendable {
        for case .remove(_, let target, _) in difference.removals {
            try remove(target, from: references)
        }
        for case .insert(_, let target, _) in difference.insertions {
            try insert(target, into: references)
        }
    }

    func log(_ text: String) {
        database.log(text)
    }

    /// `given` as this context's server names its zones, or this context's own `zone` for `nil`.
    ///
    /// - Throws: `.schema` when `given` is a zone of another type, since `@Records` cannot know the server.
    private func zone(_ given: (any Sendable)?) throws(DatabaseError) -> Server.Zone {
        guard let given else { return zone }
        guard let typed = given as? Server.Zone else {
            throw .schema("@Records asked for the zone \(given), a \(type(of: given)), but \(Server.self) names its zones as \(Server.Zone.self).")
        }
        return typed
    }
}
