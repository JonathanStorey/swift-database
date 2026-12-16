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
    /// Every call works in `Zone.default` unless given another with `in:`, as `Database` and `Batch` do, so one
    /// context keeps drafts in any number of zones, and `save()` writes them all.
    ///
    /// ```swift
    /// let context = database.mainContext   // or LocalDatabase.Context(database) for drafts kept apart
    /// var note = try context.fetch(Note.self, id: id) ?? Note(id: id)
    /// note.title = "Groceries"
    /// context.insert(note)
    /// try context.save()
    /// ```
    @MainActor @Observable
    public final class Context {
        /// The database this context reads from and saves into, as `ModelContext.container`.
        public let database: Database
        /// When this context saves on its own, or `nil` to save only when `save()` is called, as `ModelContext`'s
        /// `autosaveEnabled` does in SwiftData, though more quietly: no context autosaves unless asked, except
        /// `mainContext`, which saves `.whenInactive`.
        ///
        /// ```swift
        /// context.autosave = .whenIdle(for: .seconds(5))   // after a pause in editing, and on the way out
        /// ```
        ///
        /// `save()` and `rollback()` cancel a pending autosave. An autosave that fails keeps every draft, logs the error
        /// and hands it to `onDatabaseError(perform:)`, and the next one tries again.
        public var autosave: AutosaveStrategy? {
            didSet { autosaveTask?.cancel() }
        }
        #if canImport(Darwin)
        /// Where this context records each change so it can be undone, as `ModelContext.undoManager`, or `nil` to record
        /// none. Usually the window's, from `@Environment(\.undoManager)`.
        ///
        /// ```swift
        /// .onChange(of: undoManager, initial: true) { context.undoManager = undoManager }   // or .databaseUndo() in SwiftUI
        /// ```
        ///
        /// The manager groups the changes of one event, such as a button's action, so one undo takes back a whole
        /// `delete` with everything its rules reached. Undoing puts back what each change replaced, merged onto whatever
        /// changed since, such as a key another device saved, so it takes back only this context's change. Undo after
        /// `save()` is a change of its own, which the next save writes, as in Core Data, and `rollback()` forgets every
        /// change it could undo. A value `@DataStorage` stores saves at once and is never undone, as `@AppStorage`'s
        /// isn't.
        ///
        /// Setting another manager, such as another window's as it becomes key, or `nil`, records what follows there,
        /// or nowhere, and leaves the old one able to undo what it holds, and each redo goes back to the manager that
        /// undid.
        public var undoManager: UndoManager? {
            didSet { if let undoManager { undoManagers.add(undoManager) } }
        }
        /// Each manager this context recorded with, until it is released, so `forgetUndo()` reaches them all.
        private let undoManagers = NSHashTable<UndoManager>.weakObjects()

        /// Removes what every manager this context recorded with holds for it, and lets go of the asset files its undo
        /// could have written back, which the next transaction letting go of a file, or the next open, deletes.
        private func forgetUndo() {
            for manager in undoManagers.allObjects { manager.removeAllActions(withTarget: self) }
            let key = ObjectIdentifier(self)
            _ = database.heldAssets.withLock { $0.removeValue(forKey: key) }
        }
        #endif
        /// The draft of each value this context changed since it last saved or rolled back.
        ///
        /// Views never observe it as a whole: each read observes exactly what it depends on, and each change tells
        /// exactly what it changed, as `Dependency` names them.
        @ObservationIgnored var drafts: [Snapshot.ID: Draft] = [:]
        /// What hears each error this context catches where the app cannot, such as a failed autosave or a wrapper's
        /// write: each shown view's `onDatabaseError(perform:)` action, in the order the views appeared, the last one
        /// hearing it, so one view disappearing hands errors back to the one shown before it.
        @ObservationIgnored var errorHandlers: [(view: UUID, action: (DatabaseError) -> Void)] = [] {
            didSet {
                guard let handler = errorHandlers.last, let error = unreported else { return }
                unreported = nil
                handler.action(error)
            }
        }
        /// An error caught before any view set a handler, such as the `database(for:)` modifier's failed open, which
        /// the first handler set hears.
        @ObservationIgnored var unreported: DatabaseError?
        /// How many times each dependency has changed, so a view that kept what it read can tell whether it still
        /// holds. One never told is at 0.
        @ObservationIgnored private var versions: [Dependency: Int] = [:]
        /// Hands each committed transaction to the task following the database, until this context is released, and
        /// `nil` once `refresh()` has synced, behind every transaction committed before it.
        private let transactions: AsyncStream<Transaction?>.Continuation
        /// Each `refresh()` waiting for the context to follow everything its sync committed.
        @ObservationIgnored private var refreshes: [CheckedContinuation<Void, Never>] = []
        /// Keeps the database's handler that yields to `transactions`.
        private let observer: Observer
        /// The wait before a `.whenIdle` autosave, restarted by each change.
        @ObservationIgnored private var autosaveTask: Task<Void, Never>?
        /// The observers of the app becoming inactive or active, removed as this context is released.
        @ObservationIgnored nonisolated(unsafe) private var appObservers: [any NSObjectProtocol] = []
        /// `PRAGMA data_version` as this context last followed it, which only another connection's commit changes.
        @ObservationIgnored private var dataVersion: String?

        /// A context on `database`, saving as `autosave` says, following each transaction the database commits from
        /// then on.
        ///
        /// Views usually share `database.mainContext`. Make another for drafts kept apart from it, such as an editor
        /// whose changes are saved or dropped together, which is why a context made here never autosaves unless asked.
        public init(_ database: Database, autosave: AutosaveStrategy? = nil) {
            self.database = database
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
            dataVersion = database.noticeOtherConnections()
            // The app stopping being active: a window losing focus, the app switcher, another app or quitting. A
            // scene's phase misses the app switcher and every case on the Mac, so the system's own notifications are
            // read instead. Elsewhere, such as on Linux, there are none.
            #if os(iOS) || os(tvOS) || os(visionOS)
            let resigning: [Notification.Name] = [UIScene.willDeactivateNotification]
            let activating: [Notification.Name] = [UIScene.didActivateNotification]
            #elseif os(macOS)
            let resigning: [Notification.Name] = [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification]
            let activating: [Notification.Name] = [NSApplication.didBecomeActiveNotification]
            #else
            let resigning: [Notification.Name] = []
            let activating: [Notification.Name] = []
            #endif
            appObservers = resigning.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if self?.autosave != nil { self?.saveAutomatically() } }
                }
            }
            // The app coming back, after an extension, such as a widget or a share sheet, may have written to the file.
            appObservers += activating.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.followOtherConnections() }
                }
            }
        }

        isolated deinit {
            transactions.finish()
            for observer in appObservers { NotificationCenter.default.removeObserver(observer) }
            #if canImport(Darwin)
            // Each manager holds this context unowned, so it must forget it.
            forgetUndo()
            #endif
        }

        /// Opens or replaces the draft of `value` in `zone`, which `save()` writes as `Batch.insert` does. Its
        /// relationships are left as they are.
        ///
        /// ```swift
        /// note.title = "Groceries"
        /// context.insert(note)
        /// context.insert(shared, in: sharedZone)
        /// ```
        ///
        /// A value does not know the zone it was fetched from, so one from another zone is saved back with `in:`, and
        /// without it is a new value in `Zone.default`.
        ///
        /// A value JSON cannot hold, such as one with a `Double.nan` or an infinity, leaves the draft as it was, so a
        /// view keeps showing the last value that could be saved, and `DatabaseError.invalidValue` goes to the log, to
        /// an Xcode runtime warning and to `onDatabaseError(perform:)`.
        ///
        /// - Precondition: `T` is registered, and `value` encodes as a JSON object, unlike a type whose `encode(to:)`
        ///   writes a single value. Either mistake stops the app here, as SwiftData's `insert` does for a model not in
        ///   its schema, since no value of the type could ever be stored.
        public func insert<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) where T.ID: Codable & Sendable {
            precondition(database.types[String(describing: T.self)] != nil, "\(T.self) is not registered, so no value of it can be stored. Add it to Database(for:).")
            let row: Snapshot
            do { row = try Snapshot(value, zone: zone) } catch {
                return log(error, "The draft of \(T.self) was left as it was")
            }
            guard let json: JSONRepresentation = row.json.flatMap(JSONRepresentation.init(object:)) else {
                preconditionFailure("\(T.self) does not encode as a JSON object, so no value of it can be stored.")
            }
            write(json, to: T.self, id: value.id, in: zone)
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
        public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Zone = .default) throws(Error) -> T?
        where T.ID: Codable & Sendable {
            let value: T? = try fetch(type, at: Snapshot.ID(type, id: id, zone: zone))
            try delete([id], of: type, in: zone)
            return value
        }

        /// Drafts the deletion of the values of `type` with `ids` in `zone`, and of everything their rules reach,
        /// found together in one walk, as `deletion(of:following:references:)` finds it.
        private func delete<T: Codable & Identifiable>(_ ids: [T.ID], of type: T.Type, in zone: Zone) throws(Error) where T.ID: Codable & Sendable {
            let deletion = try Database.deletion(of: ids.map { Snapshot.ID(type, id: $0, zone: zone) }, following: database.relationships) {
                (ids) throws(Error) in try references(of: ids)
            }
            // Every value and reference reached that has no draft yet is opened from what is saved, read in two
            // statements rather than one each, a cascade's or a predicate's thousands included. Each value `ids`
            // names opens from what `type` decodes, so undo puts back a value equal to its base, as `write(_:to:type:)`
            // opens one.
            let named: Set<Snapshot.ID> = Set(ids.map { Snapshot.ID(type, id: $0, zone: zone) })
            let referenceIDs: [Snapshot.ID] = deletion.references.map { Snapshot.ID(Relationship.Reference.self, id: $0.id, zone: zone) }
            let unopened: [Snapshot.ID] = deletion.values.filter { drafts[$0] == nil }
            let unopenedReferences: [Snapshot.ID] = referenceIDs.filter { drafts[$0] == nil }
            var saved: [Snapshot.ID: Data] = (try? database.json(of: unopened)) ?? [:]
            saved.merge((try? database.json(of: unopenedReferences)) ?? [:]) { first, _ in first }
            for id in unopened + unopenedReferences {
                let data: Data? = saved[id]
                let typed: JSONRepresentation? = named.contains(id) ? data.flatMap { database.decode(type, from: $0, id: id) }
                    .flatMap { (try? Snapshot($0, zone: zone))?.json.flatMap(JSONRepresentation.init(data:)) } : nil
                drafts[id] = Draft(base: typed ?? data.flatMap(JSONRepresentation.init(data:)))
            }
            for id in deletion.values + referenceIDs { write(nil, to: id) }
        }

        /// Deletes `value` from `zone`, as `delete(_:id:in:)` does, and returns it as it was, or `nil` when there was
        /// none.
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) throws(Error) -> T? where T.ID: Codable & Sendable {
            try delete(T.self, id: value.id, in: zone)
        }

        /// Deletes each value of `type` in `zone` that `predicate` accepts, or every one for `nil`, as this context has
        /// them, each as `delete(_:id:in:)` deletes one, following its rules, and returns them as they were, as
        /// `ModelContext.delete(model:where:)`.
        ///
        /// ```swift
        /// try context.delete(Note.self, where: #Predicate { $0.isArchived })
        /// ```
        @discardableResult
        public func delete<T: Codable & Identifiable>(
            _ type: T.Type, where predicate: Predicate<T>? = nil, in zone: Zone = .default
        ) throws(Error) -> [T] where T.ID: Codable & Sendable {
            let values: [T] = try fetch(type, where: predicate, sortBy: [], offset: 0, limit: nil, observing: zone)
            // Every match in one walk of the rules, without reading any of them again.
            try delete(values.map(\.id), of: type, in: zone)
            return values
        }

        /// Deletes every value in `zone`, of every type, with every reference, as `Batch.delete(zone:)` does, as drafts
        /// like any other change: reads of `zone` are empty until `save()` deletes them, and `rollback()` brings them
        /// back. A value another device adds to `zone` before the save stays.
        ///
        /// ```swift
        /// try context.delete(zone: sharedZone)
        /// try context.save()
        /// ```
        public func delete(zone: Zone) throws(Error) {
            let (condition, arguments) = Database.condition(for: zone)
            // Each saved value opens its draft from this one read, rather than a read each.
            for row in try database.rows(where: "value IS NOT NULL AND " + condition, arguments) where drafts[row.id] == nil {
                drafts[row.id] = Draft(base: row.json.flatMap(JSONRepresentation.init(data:)))
            }
            // Values inserted here and never saved go too.
            for (identifier, draft) in drafts where identifier.zone == zone && draft.ours != nil {
                write(nil, to: identifier)
            }
        }

        /// The draft of the value of `type` with `id` in `zone`, or else its saved value, decoded as `Database.fetch`
        /// decodes it, or `nil` when it was deleted, there is none, or `type` cannot read it.
        ///
        /// Each `@Reference` and `@References` property holds its address, which `fetch(note.tags)` reads. A view reading
        /// it refreshes when that value changes, and for no other.
        public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Zone = .default) throws(Error) -> T?
        where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(type, id: id, zone: zone)
            observe(.value(identifier))
            return try fetch(type, at: identifier)
        }

        /// The value stored under `key` in `zone`, or `defaultValue` when none is, as `@DataStorage` reads it and as
        /// `UserDefaults` keeps a value under a key.
        ///
        /// A stored value is apart from every value of its type a query reads, and keys are per type, so
        /// `Preferences` under `"main"` and `Layout` under `"main"` are two values. Its type must be registered, as
        /// every stored type is, and it may hold `@Asset` properties and one-sided `@Reference` and `@References`
        /// properties, which need it to be `Identifiable`, though its `id` names nothing. It is saved at once, never
        /// drafted, as `UserDefaults` saves: `insert(_:forKey:in:)`, `Batch.insert(_:forKey:in:)` and `@DataStorage`
        /// write it, and `save()` and `rollback()` never touch it. `defaultValue` comes back as if stored there, so a reference
        /// added to it, as a draft like any other, is the stored value's. A view reading it refreshes when that value
        /// changes, and for no other.
        ///
        /// ```swift
        /// let preferences: Preferences = try context.fetch(forKey: "preferences", default: Preferences())
        /// ```
        ///
        /// - Throws: `DatabaseError.schema` when its type is not registered.
        public func fetch<T: Codable>(forKey key: String, default defaultValue: T, in zone: Zone = .default) throws(Error) -> T {
            let identifier: Snapshot.ID = try storageID(of: T.self, forKey: key, in: zone)
            observe(.value(identifier))
            if let value: T = try fetch(T.self, at: identifier) { return value }
            // Read as if stored, so its references name where it is stored.
            guard let json: Data = try? JSONEncoder().encode(defaultValue) else { return defaultValue }
            return database.decode(T.self, from: json, id: identifier) ?? defaultValue
        }

        /// Stores `value` under `key` in `zone` and saves it at once, never as a draft, as `UserDefaults.set(_:forKey:)`
        /// saves and `@DataStorage` writes, telling each view reading it without waiting to follow the save.
        ///
        /// ```swift
        /// try context.insert(preferences, forKey: "preferences")
        /// ```
        ///
        /// - Throws: `DatabaseError.schema` when its type is not registered, and `.invalidValue` when `value` cannot be
        ///   encoded.
        public func insert<T: Codable>(_ value: T, forKey key: String, in zone: Zone = .default) throws(Error) {
            let identifier: Snapshot.ID = try storageID(of: T.self, forKey: key, in: zone)
            let row = try Snapshot(value, forKey: key, zone: zone)
            // The same value again, such as a binding set twice, is no change and sends nothing.
            if drafts[identifier] == nil, let saved: Data = try database.json(of: [identifier])[identifier],
               JSONRepresentation(data: saved) == row.json.flatMap(JSONRepresentation.init(data:)) {
                return
            }
            try database.apply([.row(row)])
            // A draft, such as one a reference opened, would hide what was saved.
            if drafts.removeValue(forKey: identifier) != nil { notify(.drafts) }
            notify(.value(identifier))
        }

        /// Deletes the value of `type` stored under `key` in `zone` at once, with every reference it holds, following
        /// each delete rule, as `UserDefaults.removeObject(forKey:)` does, so `fetch(forKey:default:in:)` reads its
        /// default again.
        ///
        /// ```swift
        /// try context.delete(Preferences.self, forKey: "preferences")
        /// ```
        ///
        /// - Throws: `DatabaseError.schema` when `type` is not registered.
        public func delete<T: Codable>(_ type: T.Type, forKey key: String, in zone: Zone = .default) throws(Error) {
            let identifier: Snapshot.ID = try storageID(of: type, forKey: key, in: zone)
            try database.apply([.row(Snapshot(removing: type, forKey: key, zone: zone))])
            if drafts.removeValue(forKey: identifier) != nil { notify(.drafts) }
            notify(.value(identifier))
        }

        /// Where the value of `type` stored under `key` in `zone` is.
        ///
        /// - Throws: `.schema` when `type` is not registered.
        private func storageID<T>(of type: T.Type, forKey key: String, in zone: Zone) throws(Error) -> Snapshot.ID {
            let identifier = Snapshot.ID(type, forKey: key, zone: zone)
            guard database.schemas[identifier.type] != nil else {
                throw .schema("\(type) is not registered, so no value of it can be stored under \"\(key)\".")
            }
            return identifier
        }

        /// Why the server last refused `value` in `zone`, such as a record too large, as it saved it, or `nil` when it
        /// has not, as `Result.failure` holds why a call failed.
        ///
        /// It belongs to the saved value: a draft keeps it, and the next save clears it, since the server reads the
        /// value afresh. A view reading it refreshes when the server saves or clears one. Throw it where a failure
        /// should stop the work:
        ///
        /// ```swift
        /// if let failure = try context.failure(of: note) { throw failure }
        /// ```
        public func failure<T: Codable & Identifiable>(of value: T, in zone: Zone = .default) throws(Error) -> Server.Failure?
        where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(T.self, id: value.id, zone: zone)
            observe(.value(identifier))
            return try database.fetch(id: identifier)?.failure
        }

        /// The server's version of `value` in `zone` as it last synced, or `nil` when it never synced, as the server's
        /// `Tag` says, such as when it synced or CloudKit's system fields.
        ///
        /// A view reading it refreshes when a sync brings a new one. With `isPending(_:in:)` it tells a value the server
        /// holds exactly as this context shows it:
        ///
        /// ```swift
        /// let isSynced: Bool = try context.tag(of: note) != nil && !context.isPending(note)
        /// ```
        public func tag<T: Codable & Identifiable>(of value: T, in zone: Zone = .default) throws(Error) -> Server.Tag?
        where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(T.self, id: value.id, zone: zone)
            observe(.value(identifier))
            return try database.fetch(id: identifier)?.tag
        }

        /// Whether the server has yet to hold `value` in `zone` as this context shows it: a change in a draft, saved
        /// but not yet sent, or sent but not yet accepted, a deletion included.
        ///
        /// A view reading it refreshes as the value is edited, saved and synced. A server that never syncs, such as
        /// `Local`, leaves every saved value pending.
        public func isPending<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) throws(Error) -> Bool
        where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(T.self, id: value.id, zone: zone)
            observe(.value(identifier))
            if let draft: Draft = drafts[identifier], draft.ours != draft.base { return true }
            return try database.fetch(id: identifier)?.patch != nil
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

        /// The values of `type` with `ids` in `zone`, as `fetch(_:id:in:)` reads each, in the order of `ids`, leaving out any
        /// this context has none of, its saved values read in one statement.
        private func fetch<T: Codable & Identifiable>(_ type: T.Type, ids: [T.ID], in zone: Zone) throws(Error) -> [T] where T.ID: Codable & Sendable {
            let drafted: [Snapshot.ID: Data?] = Dictionary(ids.compactMap { id in
                let identifier = Snapshot.ID(type, id: id, zone: zone)
                return drafts[identifier].map { (identifier, $0.ours.map { Data($0.description.utf8) }) }
            }) { first, _ in first }
            return try database.fetch(type, ids: ids, in: zone, drafted: drafted)
        }

        /// The value at `identifier` as this context has it, its draft or else its saved value, decoded as `type` with
        /// its references, or `nil` when it was deleted, there is none, or `type` cannot read it.
        private func fetch<T: Decodable>(_ type: T.Type, at identifier: Snapshot.ID) throws(Error) -> T? {
            let json: Data?
            if let draft: Draft = drafts[identifier] {
                json = draft.ours.map { Data($0.description.utf8) }
            } else {
                json = try database.json(of: [identifier])[identifier]
            }
            guard let json else { return nil }
            return database.decode(type, from: json, id: identifier)
        }

        /// The values the property at `address` points at now, drafts included, in the order they were added, leaving out
        /// any deleted one, or for a property holding one, its newest, with what the list depends on: the property's
        /// references, and every reference its zone saves, since the database names a reference it commits by the
        /// reference's own id.
        ///
        /// - Throws: `.schema` when `address` names no `@Reference` or `@References` property.
        func read<T: Codable & Identifiable>(_ address: Relationship.Address, of type: T.Type) throws(Error) -> Read<T> where T.ID: Codable & Sendable {
            let (ids, zone, dependencies) = try targets(at: address, of: type)
            return (try fetch(T.self, ids: ids, in: zone), zone, dependencies)
        }

        /// The ids of the values the property at `address` points at now, drafts included, in the order they were
        /// added, or for a property holding one, its newest, with their zone and what they depend on, as `read(_:of:)`
        /// reads them.
        ///
        /// - Throws: `.schema` when `address` names no `@Reference` or `@References` property.
        private func targets<T: Identifiable>(at address: Relationship.Address, of type: T.Type) throws(Error) -> (ids: [T.ID], zone: Zone, dependencies: [Dependency])
        where T.ID: Codable & Sendable {
            let sourceID: Snapshot.ID = try id(of: address)
            // Set by `id(of:)`, which checks it.
            let source: Relationship.Reference.Path = address.source!
            let ids: [T.ID] = address.ids(of: T.self, in: try references(of: [sourceID]))
            let dependencies: [Dependency] = [.references(source, sourceID.zone), .values(Relationship.Reference.typeName, sourceID.zone)]
            let isMany: Bool = database.relationships[source.name]?.isMany ?? true
            return (isMany ? ids : Array(ids.suffix(1)), sourceID.zone, dependencies)
        }

        /// How many values the `@References` property read by `values` points at, as this context has them now, drafts
        /// included, leaving out any deleted one, as `fetch(_:)` reads them, but without decoding any, as
        /// `ModelContext.fetchCount(_:)` counts without fetching. A view reading it refreshes when the references, or
        /// whether one of their values exists, change.
        ///
        /// ```swift
        /// Text("\(try context.fetchCount(note.tags)) tags")
        /// ```
        ///
        /// - Throws: `DatabaseError.schema` when `values` reads no `@References` property, as a plain array does.
        public func fetchCount<T: Codable & Identifiable>(_ values: @autoclosure () throws(DatabaseError) -> [T]) throws(Error) -> Int
        where T.ID: Codable & Sendable {
            let (ids, zone, dependencies) = try targets(at: try Relationship.Address.reported(by: values), of: T.self)
            let identifiers: [Snapshot.ID] = ids.map { Snapshot.ID(T.self, id: $0, zone: zone) }
            for dependency in dependencies + identifiers.map(Dependency.value) { observe(dependency) }
            let saved: [Snapshot.ID: Data] = try database.json(of: identifiers.filter { drafts[$0] == nil })
            return identifiers.count { drafts[$0].map { $0.ours != nil } ?? (saved[$0] != nil) }
        }

        /// Adds `target` to the `@References` property `values` reads, after the others, from either side, as setting
        /// it in SwiftData does.
        ///
        /// ```swift
        /// try context.insert(note, into: folder.notes)
        /// try context.insert(tag, into: note.tags)
        /// ```
        ///
        /// A model holds no references, so `note.tags` itself is always empty. It is read for which property it is, and
        /// whose, as `Relationship.Address.reported(by:)` describes.
        ///
        /// A side holding one value holds only the new one, so adding a note to a folder takes it out of its old
        /// folder. A reference already there keeps its place, so order never shuffles. A source or target this context
        /// has no value for, being new or deleted here or elsewhere, is inserted as given, so a new folder and a new
        /// note are related in one call, and a reference brings back a value that was deleted.
        ///
        /// The reference is written in the zone the source was fetched from, since references never cross zones, or for
        /// a value made in code, the zone this context inserted it in, else `Zone.default`.
        ///
        /// - Throws: `DatabaseError.schema` when `values` reads no `@References` property, as a plain array does, or
        ///   the property relates a value to itself, and `.invalidValue` when the source or `target` cannot be encoded.
        public func insert<Target: Codable & Identifiable>(_ target: Target, into values: @autoclosure () throws(DatabaseError) -> [Target]) throws(Error)
        where Target.ID: Codable & Sendable {
            try insert(target, into: try Relationship.Address.reported(by: values))
        }

        /// Removes `target` from the `@References` property `values` reads, in the zone its source was fetched from.
        /// Both values stay, unless the property is `.deleteOrphans` and nothing holds `target` when the context saves.
        ///
        /// ```swift
        /// try context.remove(tag, from: note.tags)
        /// ```
        public func remove<Target: Codable & Identifiable>(_ target: Target, from values: @autoclosure () throws(DatabaseError) -> [Target]) throws(Error)
        where Target.ID: Codable & Sendable {
            try remove(target, from: try Relationship.Address.reported(by: values))
        }

        /// Points the `@Reference` property `value` reads at `target`, replacing what it held, as the
        /// `@References` overload adds to a list:
        ///
        /// ```swift
        /// try context.insert(folder, into: note.folder)
        /// ```
        public func insert<Target: Codable & Identifiable>(_ target: Target, into value: @autoclosure () throws(DatabaseError) -> Target?) throws(Error)
        where Target.ID: Codable & Sendable {
            try insert(target, into: try Relationship.Address.reported(by: value))
        }

        /// Removes `target` from the `@Reference` property `value` reads, when it holds it:
        ///
        /// ```swift
        /// try context.remove(folder, from: note.folder)
        /// ```
        public func remove<Target: Codable & Identifiable>(_ target: Target, from value: @autoclosure () throws(DatabaseError) -> Target?) throws(Error)
        where Target.ID: Codable & Sendable {
            try remove(target, from: try Relationship.Address.reported(by: value))
        }

        /// The values of `type` in `zone` that `predicate` accepts, sorted by `sortBy`, past the first `offset`, and at
        /// most `limit` of them, as this context has them, as `ModelContext.fetch(_:)`, so a view shows any zone without
        /// touching the drafts this context keeps in others.
        ///
        /// The answer is exactly what `Database.fetch` would give if every draft were saved, since SQLite answers it with
        /// the drafts in `zone` written in for the one statement and taken out again, so the predicate, sort, offset and
        /// limit run once, in SQL, over saved values and drafts alike. A view reading it refreshes when a draft or the
        /// database changes.
        ///
        /// ```swift
        /// let notes: [Note] = try context.fetch(Note.self, where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)])
        /// let shared: [Note] = try context.fetch(Note.self, sortBy: [SortDescriptor(\.title)], in: sharedZone)
        /// ```
        public func fetch<T: Codable & Identifiable>(
            _ type: T.Type, where predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = [], offset: Int = 0, limit: Int? = nil,
            in zone: Zone = .default
        ) throws(Error) -> [T] where T.ID: Codable & Sendable {
            observing((try fetch(type, where: predicate, sortBy: sortBy, offset: offset, limit: limit, observing: zone), zone,
                       dependencies(of: type, where: predicate, sortBy: sortBy, in: zone)))
        }

        /// The values `fetch(_:where:sortBy:offset:limit:in:)` returns, observing nothing.
        private func fetch<T: Codable & Identifiable>(
            _ type: T.Type, where predicate: Predicate<T>?, sortBy: [SortDescriptor<T>], offset: Int, limit: Int?, observing zone: Zone
        ) throws(Error) -> [T] where T.ID: Codable & Sendable {
            try database.fetch(type, where: predicate, sortBy: sortBy, offset: offset, limit: limit, drafts: changedDrafts(of: String(describing: type), in: zone), in: zone)
        }

        /// How many values of `type` in `zone` `predicate` accepts, as this context has them, as
        /// `ModelContext.fetchCount(_:)`.
        ///
        /// ```swift
        /// let archived: Int = try context.fetchCount(Note.self, where: #Predicate { $0.isArchived })
        /// ```
        public func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil, in zone: Zone = .default) throws(Error) -> Int
        where T.ID: Codable & Sendable {
            for dependency in dependencies(of: type, where: predicate, sortBy: [], in: zone) { observe(dependency) }
            return try fetchCount(type, where: predicate, observing: zone)
        }

        /// How many values `fetchCount(_:where:in:)` counts, observing nothing.
        private func fetchCount<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>?, observing zone: Zone) throws(Error) -> Int where T.ID: Codable & Sendable {
            try database.fetchCount(type, where: predicate, drafts: changedDrafts(of: String(describing: type), in: zone), in: zone)
        }

        /// Each draft in `zone` that a query of type `name` reads and that differs from what is saved, as the row
        /// `save()` would write for it, so the query reads them as saved: the values of `name`, each reference with an
        /// end of `name`, which its predicate and its values' relationships read, and the values of each type its
        /// relationships hold, which a predicate such as `$0.tags.contains { $0.name == "Rock" }` reads. A predicate
        /// never reads the relationships of those, so no other draft is written.
        private func changedDrafts(of name: String, in zone: Zone) -> [Snapshot] {
            let related: Set<String> = Set(database.relationships.compactMap { path, pairing in path.hasPrefix(name + ".") ? pairing.target : nil })
            return drafts.compactMap { id, draft in
                guard id.zone == zone, draft.ours != draft.base else { return nil }
                if id.type == Relationship.Reference.typeName {
                    guard let reference = (draft.ours ?? draft.base).flatMap({ try? $0.decode(Relationship.Reference.self) }),
                          reference.source.type == name || reference.target.type == name else { return nil }
                } else if id.type != name, !related.contains(id.type) {
                    return nil
                }
                return Snapshot(id: id, json: draft.ours.map { Data($0.description.utf8) }, tag: nil)
            }
        }

        /// Whether `save()` has anything to write, as `ModelContext.hasChanges`.
        ///
        /// A draft put back as it was saved, such as a value inserted unchanged, is not a change.
        ///
        /// ```swift
        /// Button("Save") { try? context.save() }.disabled(!context.hasChanges)
        /// ```
        public var hasChanges: Bool {
            observe(.drafts)
            return drafts.values.contains { $0.ours != $0.base }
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
                // As stored, so a new value is written as it comes.
                return .editing(Snapshot(id: id, json: draft.ours?.storedText.map { Data($0.utf8) }, tag: nil), base: draft.base)
            }
            try database.apply(changes)
            // Every value reads as it did, now from the database, whose transaction tells each view what it saved.
            drafts = [:]
            notify(.drafts)
        }

        /// Discards every draft, references included, so reads show the saved values again, as
        /// `ModelContext.rollback()`.
        ///
        /// ```swift
        /// Button("Cancel", role: .cancel) { context.rollback() }
        /// ```
        public func rollback() {
            autosaveTask?.cancel()
            let dropped: [Snapshot.ID: Draft] = drafts
            drafts = [:]
            for (id, draft) in dropped { changed(id, from: draft.ours, to: draft.base) }
            notify(.drafts)
            #if canImport(Darwin)
            forgetUndo()
            #endif
        }

        /// Saves every draft for `autosave`, reporting a failure and keeping the drafts, so the next autosave tries again.
        private func saveAutomatically() {
            guard hasChanges else { return }
            do { try save() } catch {
                log(error, "autosave failed, every draft kept")
            }
        }

        /// Tells every view that read anything from this context to read it again, when another connection, such as an
        /// app extension's, committed since the context last looked, as the app becoming active asks. The database hands
        /// every observer a transaction naming every stored value, which a value deleted outright is not among, so
        /// the views are told here.
        func followOtherConnections() {
            let version: String? = database.noticeOtherConnections()
            guard version != dataVersion else { return }
            dataVersion = version
            notify(.anything)
        }

        /// Brings this context up to date with `transaction`, which the database committed, as Core Data's
        /// `mergeChanges(fromContextDidSave:)` brings a context up to date with another's save.
        ///
        /// Each draft of a changed value is rebased onto what is saved now: an untouched draft takes the saved value,
        /// an edit is merged onto it as `save()` would merge it, and an edit of a value deleted elsewhere is kept, to
        /// be saved as new. A drafted reference to a value deleted elsewhere is dropped, unless this context keeps the
        /// value, since the database deletes the saved references of a value a server deletes.
        ///
        /// Each view that read a value the transaction names, or a list of its type, refreshes, as does one that read a
        /// draft the transaction changed.
        func mergeChanges(from transaction: Transaction) {
            // A value the server confirmed is saved as it was, so only what reads its tag or pending state refreshes.
            for id in transaction.confirmed { notify(.value(id)) }
            // Each view reads again on its own once told, so only what this context holds is read here.
            var lists: Set<Dependency> = []
            for id in transaction.ids {
                notify(.value(id))
                lists.insert(.values(id.type, id.zone))
            }
            for list in lists { notify(list) }
            // The value at each end of a drafted reference, whose deletion elsewhere drops the reference.
            var ends: Set<Snapshot.ID> = []
            for (key, draft) in drafts where key.type == Relationship.Reference.typeName {
                guard let reference = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }) else { continue }
                for end in [reference.source, reference.target] { ends.insert(Snapshot.ID(type: end.type, stored: end.id, zone: key.zone)) }
            }
            // What is read: each drafted value, and each value a drafted reference names that this context does not
            // keep, to see whether it was deleted.
            var values: [Snapshot.ID] = []
            var references: [Snapshot.ID] = []
            for id in transaction.ids {
                if id.type == Relationship.Reference.typeName {
                    if drafts[id] != nil { references.append(id) }
                } else if drafts[id] != nil || ends.contains(id) {
                    values.append(id)
                }
            }
            guard var found: [Snapshot.ID: Data] = try? database.json(of: values) else { return }
            // A list of references reads the `snapshots` view once for them all.
            guard let read: [Snapshot.ID: Data] = try? database.json(of: references) else { return }
            found.merge(read) { first, _ in first }
            for id in values + references {
                let saved: JSONRepresentation? = found[id].flatMap(JSONRepresentation.init(data:))
                if let draft: Draft = drafts[id], draft.base != saved {
                    let ours: JSONRepresentation? = draft.ours
                    if draft.ours == draft.base {
                        draft.ours = saved
                    } else if let ours: JSONRepresentation = draft.ours, let saved {
                        draft.ours = database.merging(ours, from: draft.base, onto: saved, type: id.type) ?? ours
                    }
                    draft.base = saved
                    changed(id, from: ours, to: draft.ours)
                    notify(.drafts)
                }
                guard saved == nil, id.type != Relationship.Reference.typeName, drafts[id]?.ours == nil else { continue }
                for (key, draft) in drafts where key.type == Relationship.Reference.typeName && key.zone == id.zone {
                    guard let reference = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }),
                          [reference.source, reference.target].contains(where: { $0.type == id.type && $0.id == id.id }) else { continue }
                    drafts[key] = nil
                    changed(key, from: draft.ours, to: nil)
                }
            }
        }

        /// Adds `target` to the property at `address`, as the public overloads describe.
        private func insert<Target: Codable & Identifiable>(_ target: Target, into address: Relationship.Address) throws(Error)
        where Target.ID: Codable & Sendable {
            let sourceID: Snapshot.ID = try id(of: address)
            let zone: Zone = sourceID.zone
            let found = try Database.reference(from: sourceID, at: address.source?.path,
                                               to: Snapshot.ID(Target.self, id: target.id, zone: zone), following: database.relationships)
            // A value this context has none of, being new or deleted here or elsewhere, comes back as it was read.
            let sourceIsHere: Bool
            if let draft: Draft = drafts[sourceID] { sourceIsHere = draft.ours != nil } else {
                sourceIsHere = try database.json(of: [sourceID])[sourceID] != nil
            }
            // Each is encoded before anything changes, so a value JSON cannot hold throws, drafting nothing.
            let sourceValue: JSONRepresentation? = sourceIsHere ? nil : try Snapshot(sourceAt: address, zone: zone).json.flatMap(JSONRepresentation.init(data:))
            let isTargetHere: Bool = try fetch(Target.self, at: Snapshot.ID(Target.self, id: target.id, zone: zone)) != nil
            if !isTargetHere {
                _ = try Snapshot(target, zone: zone)
                #if DEBUG
                let targetID = Snapshot.ID(Target.self, id: target.id, zone: zone)
                // A draft in another zone counts too, such as a tag inserted there and not yet saved.
                if drafts.contains(where: { $0.key.type == targetID.type && $0.key.id == targetID.id && $0.key.zone != zone && $0.value.ours != nil }) {
                    database.warn("Relating saves \(targetID.text) as a new value in zone \(zone.name), since references never cross zones, while another zone holds a \(targetID.type) with that id. The two then change apart.")
                } else {
                    database.connection.withLock { database.warnOfCopy(targetID, in: $0) }
                }
                #endif
            }
            if let sourceValue { write(sourceValue, to: sourceID) }
            if !isTargetHere { insert(target, in: zone) }
            // Added already, so it keeps its timestamp and its place.
            guard try !self.references(of: [sourceID]).contains(where: { $0.id == found.reference.id }) else { return }
            // Each side holding one value lets go of the one it held, such as the note's old folder.
            for end in found.replacing {
                for old in try self.references(of: [end.value]) where old.source == end.path || old.target == end.path {
                    write(nil, to: Relationship.Reference.self, id: old.id, in: zone)
                }
            }
            insert(found.reference, in: zone)
        }

        /// Removes `target` from the property at `address`, as the public overloads describe.
        private func remove<Target: Codable & Identifiable>(_ target: Target, from address: Relationship.Address) throws(Error)
        where Target.ID: Codable & Sendable {
            let sourceID: Snapshot.ID = try id(of: address)
            let found = try Database.reference(from: sourceID, at: address.source?.path,
                                               to: Snapshot.ID(Target.self, id: target.id, zone: sourceID.zone), following: database.relationships)
            write(nil, to: Relationship.Reference.self, id: found.reference.id, in: sourceID.zone)
        }

        /// The value holding the property at `address`, in the zone it was fetched from, or for one made in code, the
        /// zone this context inserted it in, else `Zone.default`.
        ///
        /// - Throws: `.schema` when `address` names no `@Reference` or `@References` property, as a view's storage
        ///   before it is handed one.
        private func id(of address: Relationship.Address) throws(Error) -> Snapshot.ID {
            guard let source = address.source, database.relationships[source.name] != nil else {
                throw .schema("\(address.source?.name ?? "This property") is not a @Reference or @References property of a value.")
            }
            if let zone: Zone = address.zone {
                return Snapshot.ID(type: source.type, stored: source.id, zone: zone)
            }
            // A value made in code knows no zone, so it is where this context holds it, such as `insert(_:in:)` put it.
            let zones: [Zone] = drafts.compactMap { key, draft in key.type == source.type && key.id == source.id && draft.ours != nil ? key.zone : nil }
            return Snapshot.ID(type: source.type, stored: source.id, zone: zones.count == 1 ? zones[0] : Zone.default)
        }

        /// Every reference touching any of `ids`, all in one zone, from their own properties or as a one-sided
        /// reference's target: their saved references as their drafted references change them.
        func references(of ids: [Snapshot.ID]) throws(Error) -> [Relationship.Reference] {
            guard let zone: Zone = ids.first?.zone else { return [] }
            let type: String = Relationship.Reference.typeName
            let saved: [Relationship.Reference] = try database.references(of: ids)
            var references: [Relationship.Reference] = saved.filter { drafts[Snapshot.ID(type: type, id: $0.id, zone: zone)] == nil }
            // Each value as a reference's end names it: its type and its id's text.
            let values: Set<[String]> = Set(ids.map { [$0.type, $0.id] })
            for (key, draft) in drafts where key.type == type && key.zone == zone {
                guard let reference = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }),
                      [reference.source, reference.target].contains(where: { values.contains([$0.type, $0.id]) }) else { continue }
                references.append(reference)
            }
            return references
        }

        /// Sets the draft of the value of `type` with `id` in `zone` to `json`, opening it from its saved value as `type`
        /// decodes and encodes it, so a value inserted unchanged equals its base.
        private func write<T: Codable & Identifiable>(_ json: JSONRepresentation?, to type: T.Type, id: T.ID, in zone: Zone) where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(type, id: id, zone: zone)
            write(json, to: identifier) { saved in
                database.decode(type, from: saved, id: identifier).flatMap { (try? Snapshot($0, zone: zone))?.json.flatMap(JSONRepresentation.init(data:)) }
            }
        }

        /// Sets the draft of the value `identifier` to `json`, opening it as `draft(for:reading:)` does, and tells each
        /// view that read what changed.
        private func write(_ json: JSONRepresentation?, to identifier: Snapshot.ID, reading read: (Data) -> JSONRepresentation? = { _ in nil }) {
            let draft: Draft = draft(for: identifier, reading: read)
            let old: JSONRepresentation? = draft.ours
            draft.ours = json
            changed(identifier, from: old, to: json)
            #if canImport(Darwin)
            // An undo or redo, which may run in another window's manager than the one recording, registers its opposite
            // with the manager running it.
            let manager: UndoManager? = undoManagers.allObjects.first { $0.isUndoing || $0.isRedoing } ?? undoManager
            guard old != json, let manager else { return }
            // A saved deletion or a replaced file lets go of the file `old` names, and undoing it must find the file.
            let names: Set<String> = database.assetNames(in: old, type: identifier.type)
            let key = ObjectIdentifier(self)
            if !names.isEmpty { database.heldAssets.withLock { $0[key, default: []].formUnion(names) } }
            // Undoing writes `old` back, merged onto whatever the value holds by then, so a key changed since, such as
            // by another device, keeps that change. Writing it registers the redo, as the manager is undoing.
            manager.registerUndo(withTarget: self) { context in
                let now: JSONRepresentation? = context.draft(for: identifier).ours
                var restored: JSONRepresentation? = old
                if now != json, let old, let now {
                    restored = context.database.merging(old, from: json, onto: now, type: identifier.type) ?? old
                }
                context.write(restored, to: identifier)
            }
            #endif
        }

        /// Tells each view that read what changing the value `identifier` from `old` to `new` changed: the value, each
        /// property whose JSON differs, which values its type has when it came or went, and what is unsaved. A
        /// reference changes the properties holding it, never the values at its ends, which hold only their address.
        private func changed(_ identifier: Snapshot.ID, from old: JSONRepresentation?, to new: JSONRepresentation?) {
            guard old != new else { return }
            notify(.drafts)
            let zone: Zone = identifier.zone
            guard identifier.type == Relationship.Reference.typeName else {
                notify(.value(identifier))
                notify(.property(nil, of: identifier.type, zone))
                guard case .object(let before)? = old, case .object(let after)? = new else {
                    notify(.values(identifier.type, zone))
                    return
                }
                // Each key added, removed or holding other JSON.
                let keys: Set<String> = Set(before.map { $0.key } + after.map { $0.key })
                for key in keys where old?[key] != new?[key] {
                    notify(.property(key, of: identifier.type, zone))
                }
                return
            }
            guard let reference = (new ?? old).flatMap({ try? $0.decode(Relationship.Reference.self) }) else { return }
            for end in [reference.source, reference.target] {
                notify(.references(end, zone))
                if let path: String = end.path { notify(.property(path, of: end.type, zone)) }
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
            let saved: Data? = (try? database.json(of: [identifier]))?[identifier]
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

    /// What a read depends on, and so what a change tells, as Observation tracks a property by its key path: a view
    /// refreshes exactly when something it read changes.
    enum Dependency: Hashable {
        /// One value: its JSON or its references.
        case value(Database.Snapshot.ID)
        /// Which values of a type, by name, a zone holds: one added or deleted, or anything the database committed to
        /// one, since a transaction names only ids.
        case values(String, Zone)
        /// One property of the values of a type in a zone, by JSON key or by a relationship's name, or any property for
        /// `nil`.
        case property(String?, of: String, Zone)
        /// The references of one value's property, at either end, by its path.
        case references(Relationship.Reference.Path, Zone)
        /// Whether anything is unsaved.
        case drafts
        /// Anything at all, which every read depends on, since another connection's commits, such as an app
        /// extension's, name nothing.
        case anything
    }

    /// A read's values, the zone they are in, and what they depend on as a list, apart from each value itself.
    typealias Read<T> = (values: [T], zone: Zone, dependencies: [Dependency])


    /// The key path a view observes `dependency` through, one for each, never read for its value, which `versions`
    /// keeps.
    private nonisolated subscript(changes dependency: Dependency) -> Int { 0 }

    /// Observes `dependency` for the view reading it, as an `@Observable` property's getter does.
    private func observe(_ dependency: Dependency) {
        access(keyPath: \.[changes: dependency])
        access(keyPath: \.[changes: Dependency.anything])
    }

    /// Tells each view that observed `dependency` that it changed, as an `@Observable` property's setter does.
    private func notify(_ dependency: Dependency) {
        withMutation(keyPath: \.[changes: dependency]) {
            versions[dependency, default: 0] += 1
        }
    }

    /// `read`'s values, observing what the list depends on and each value.
    func observing<T: Identifiable>(_ read: Read<T>) -> [T] where T.ID: Codable & Sendable {
        for dependency in read.dependencies { observe(dependency) }
        for value in read.values { observe(.value(Database.Snapshot.ID(T.self, id: value.id, zone: read.zone))) }
        return read.values
    }

    /// What a query on the values of `type` in `zone` depends on as a list: which values there are, every reference
    /// when the predicate tests one, and each property `predicate` and `sortBy` read, or any property when one cannot be
    /// named.
    private func dependencies<T: Codable & Identifiable>(
        of type: T.Type, where predicate: Predicate<T>?, sortBy: [SortDescriptor<T>], in zone: Zone
    ) -> [Dependency] {
        let name: String = String(describing: type)
        var properties: Set<String?> = []
        for descriptor in sortBy {
            if case .key(let key)? = descriptor.keyPath.flatMap({ JSONRepresentation.Path(keyPath: $0) })?.first {
                properties.insert(key)
            } else {
                properties.insert(nil)
            }
        }
        // Each related type's values the predicate reads, such as `Tag`'s `name` for `$0.tags.contains { $0.name == "Rock" }`.
        var targets: [Dependency] = []
        if let predicate {
            if let translated: PredicateSQL = try? PredicateSQL(
                predicate, on: "value", schemas: database.schemas, relationships: database.relationships, zone: Database.condition(for: zone)
            ) {
                properties.formUnion(translated.properties.map { $0 })
                for (target, keys) in translated.targets {
                    targets += [.values(target, zone)] + keys.map { .property($0, of: target, zone) }
                }
            } else {
                properties.insert(nil)
            }
        }
        // Every reference, when the predicate tests one, or reads what cannot be named.
        let readsReferences: Bool = properties.contains { property in property.map { database.relationships["\(name).\($0)"] != nil } ?? true }
        return [.values(name, zone)] + (readsReferences ? [.values(Relationship.Reference.typeName, zone)] : [])
            + properties.map { .property($0, of: name, zone) } + targets
    }

    /// One value's unsaved change: the value as the app changed it, and the saved value it started from.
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
    /// The context views share, as `ModelContainer.mainContext`: made on first use, saving `.whenInactive`, and kept as
    /// long as the database. The context keeps its database too, so once this is read the database is never released.
    /// Code that opens and closes databases, such as tests or one database per document, makes its own contexts.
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
        _ type: T.Type, where predicate: Predicate<T>?, sortBy: [SortDescriptor<T>], limit: Int?, zone given: Zone?
    ) throws(DatabaseError) -> Observed<T> where T.ID: Codable & Sendable {
        let zone: Zone = given ?? .default
        let dependencies: [Dependency] = dependencies(of: type, where: predicate, sortBy: sortBy, in: zone)
        let values: [T] = try fetch(type, where: predicate, sortBy: sortBy, offset: 0, limit: limit, observing: zone)
        var observed: Observed<T> = observed((values, zone, dependencies))
        // A page short of `limit` may still have more past it, when a value it read could not be decoded, so a limited
        // read is always counted, and the count includes those values.
        if limit != nil { observed.count = try fetchCount(type, where: predicate, observing: zone) }
        return observed
    }

    func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone given: Zone?) throws(DatabaseError) -> (value: T, stamp: Stamp)?
    where T.ID: Codable & Sendable {
        let identifier = Database.Snapshot.ID(type, id: id, zone: given ?? .default)
        guard let value: T = try fetch(type, at: identifier) else { return nil }
        return (value, stamp([.value(identifier)]))
    }

    func query<T: Decodable>(_ type: T.Type, where predicate: Predicate<T>?, zone given: Zone?) -> [String]? {
        var arguments: [(any Sendable)?] = []
        guard let condition: String = try? database.condition(of: String(describing: type), where: predicate, in: given ?? .default, arguments: &arguments) else { return nil }
        // Bytes by their contents, which their description leaves out.
        return [condition] + arguments.map { ($0 as? Data)?.base64EncodedString() ?? String(describing: $0) }
    }

    func fetch<Target: Codable & Identifiable>(_ address: Relationship.Address, of type: Target.Type) throws(DatabaseError) -> Observed<Target>
    where Target.ID: Codable & Sendable {
        observed(try read(address, of: type))
    }

    func observe<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone given: Zone?) throws(DatabaseError) -> Observed<T>
    where T.ID: Codable & Sendable {
        let identifier = Database.Snapshot.ID(type, id: id, zone: given ?? .default)
        let value: T? = try fetch(type, at: identifier)
        let stamp: Stamp = stamp([.value(identifier)])
        return Observed(values: value.map { [$0] } ?? [], count: value == nil ? 0 : 1, stamp: stamp, stamps: value == nil ? [] : [stamp])
    }

    func insert<T: Codable & Identifiable>(_ value: T, zone: Zone?) throws(DatabaseError) where T.ID: Codable & Sendable {
        insert(value, in: zone ?? .default)
    }

    func fetch<T: Codable>(forKey key: String, default defaultValue: T, zone given: Zone?) throws(DatabaseError) -> T {
        try fetch(forKey: key, default: defaultValue, in: given ?? .default)
    }

    func insert<T: Codable>(_ value: T, forKey key: String, zone given: Zone?) throws(DatabaseError) {
        try insert(value, forKey: key, in: given ?? .default)
    }

    func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone: Zone?) throws(DatabaseError) where T.ID: Codable & Sendable {
        try delete(type, id: id, in: zone ?? .default)
    }

    /// Removes a reference for each removal, then adds one for each insertion, as `remove(_:from:at:)` and
    /// `insert(_:into:at:)` do, inserting a value this context has none of.
    ///
    /// A reference's place is when it was added, so each insertion is added last, whatever its offset, and a property
    /// holding one replaces what it held.
    func apply<Target: Codable & Identifiable>(_ difference: CollectionDifference<Target>, to address: Relationship.Address) throws(DatabaseError)
    where Target.ID: Codable & Sendable {
        for case .remove(_, let target, _) in difference.removals {
            try remove(target, from: address)
        }
        for case .insert(_, let target, _) in difference.insertions {
            try insert(target, into: address)
        }
    }

    func zone(of address: Relationship.Address) throws(DatabaseError) -> Zone {
        try id(of: address).zone
    }

    func isCurrent(_ stamp: Stamp, observing: Bool) -> Bool {
        var isCurrent: Bool = true
        for (key, version) in stamp {
            guard let dependency = key.base as? Dependency else { return false }
            if observing { observe(dependency) }
            if versions[dependency, default: 0] != version {
                isCurrent = false
                if !observing { return false }
            }
        }
        return isCurrent
    }

    func log(_ error: DatabaseError, _ text: String) {
        database.log(error, text)
        errorHandlers.last?.action(error)
    }

    /// `read` with what the list depends on, and each value its own id, as they are now.
    private func observed<T: Identifiable>(_ read: Read<T>) -> Observed<T> where T.ID: Codable & Sendable {
        Observed(values: read.values, count: read.values.count, stamp: stamp(read.dependencies),
                 stamps: read.values.map { stamp([.value(Database.Snapshot.ID(T.self, id: $0.id, zone: read.zone))]) })
    }

    /// Each of `dependencies`, and `.anything`, with how many times it has changed.
    private func stamp(_ dependencies: [Dependency]) -> Stamp {
        Dictionary((dependencies + [.anything]).map { (AnyHashable($0), versions[$0, default: 0]) }) { first, _ in first }
    }
}
