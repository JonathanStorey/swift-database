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
        /// isn't. Setting another manager forgets what the old one held for this context.
        public var undoManager: UndoManager? {
            didSet { if oldValue !== undoManager { oldValue?.removeAllActions(withTarget: self) } }
        }
        #endif
        /// The draft of each value this context changed since it last saved or rolled back.
        ///
        /// Views never observe it as a whole: each read observes exactly what it depends on, and each change tells
        /// exactly what it changed, as `Dependency` names them.
        @ObservationIgnored var drafts: [Snapshot.ID: Draft] = [:] { didSet { draftChanges &+= 1 } }
        /// How many times `drafts` or a draft in it changed, so references read with an unchanged count, and an unchanged
        /// `Database.changes`, are what this context would read again.
        @ObservationIgnored private var draftChanges: Int = 0
        /// What hears each error this context catches where the app cannot, such as a failed autosave or a wrapper's
        /// write, as `onDatabaseError(perform:)` sets it.
        @ObservationIgnored var errorHandler: ((DatabaseError) -> Void)?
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
        /// The observers of the app becoming inactive, removed as this context is released.
        @ObservationIgnored nonisolated(unsafe) private var deactivations: [any NSObjectProtocol] = []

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

        isolated deinit {
            transactions.finish()
            for deactivation in deactivations { NotificationCenter.default.removeObserver(deactivation) }
            #if canImport(Darwin)
            // The manager holds this context unowned, so it must forget it.
            undoManager?.removeAllActions(withTarget: self)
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
        /// - Precondition: `T` is registered, and `value` encodes as a JSON object, unlike a type whose `encode(to:)`
        ///   writes a single value. Either mistake stops the app here, as SwiftData's `insert` does for a model not in
        ///   its schema, since no value of the type could ever be stored.
        public func insert<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) where T.ID: Codable & Sendable {
            precondition(database.types[String(describing: T.self)] != nil, "\(T.self) is not registered, so no value of it can be stored. Add it to Database(for:).")
            guard let json: JSONRepresentation = Snapshot(value, zone: zone).json.flatMap(JSONRepresentation.init(object:)) else {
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
            let deletion = try Database.deletion(of: Snapshot.ID(type, id: id, zone: zone), following: database.relationships) { (id) throws(Error) in
                try references(of: id)
            }
            write(nil, to: type, id: id, in: zone)
            for other in deletion.values.dropFirst() {
                write(nil, to: other)
            }
            for reference in deletion.references {
                write(nil, to: Snapshot.ID(Relationship.Reference.self, id: reference.id, zone: zone))
            }
            return value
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
            for value in values {
                try delete(type, id: value.id, in: zone)
            }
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
        /// Each `@Reference` and `@References` property holds the value's references as this context has them, unsaved
        /// references included. A view reading it refreshes when that value changes, and for no other.
        public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Zone = .default) throws(Error) -> T?
        where T.ID: Codable & Sendable {
            let identifier = Snapshot.ID(type, id: id, zone: zone)
            observe(.value(identifier))
            // A type with only `@Relationships` and `@Relationship` properties carries no references.
            if database.schemas[identifier.type]?.readsReferences != false { observe(.values(Self.referenceType, zone)) }
            return try fetch(type, at: identifier)
        }

        /// The value `reference` points at, as this context has it now, or `nil` when it holds none or its target was
        /// deleted.
        ///
        /// It is read afresh, as `fetch(_:)` reads a list: a `@Reference` property's newest target, so a folder set
        /// anywhere since `reference` was read shows, and an element of a `@References` list its own target, while the
        /// list still holds it. `nil` itself, read from no property, points at nothing.
        ///
        /// ```swift
        /// let folder: Folder? = try context.fetch(note.folder)
        /// ```
        public func fetch<T: Codable & Identifiable>(_ reference: Reference<T>) throws(Error) -> T? where T.ID: Codable & Sendable {
            observing(try read(reference)).first
        }

        /// The values `references` point at, as this context has them now, in the order they were added, leaving out any
        /// deleted one.
        ///
        /// They are read afresh, drafts included, from the value holding `references` in the zone it was fetched from,
        /// or for a value made in code, the zone this context inserted it in, else `Zone.default`, so a reference
        /// added or removed anywhere since `references` was read shows.
        ///
        /// ```swift
        /// let tags: [Tag] = try context.fetch(note.tags)
        /// ```
        ///
        /// - Throws: `DatabaseError.schema` when `references` were read from no property pointing at `T`.
        public func fetch<T: Codable & Identifiable>(_ references: References<T>) throws(Error) -> [T] where T.ID: Codable & Sendable {
            observing(try read(references))
        }

        /// `value` as this context has it now: its draft, else its saved value, or `nil` when it was deleted.
        ///
        /// It reads and never writes, so a draft stays a draft, and `rollback()` is what drops one. It reads from
        /// `zone`, since a value does not know the zone it came from.
        ///
        /// ```swift
        /// note = try context.refresh(note) ?? note
        /// ```
        public func refresh<T: Codable & Identifiable>(_ value: T, in zone: Zone = .default) throws(Error) -> T?
        where T.ID: Codable & Sendable {
            try fetch(T.self, id: value.id, in: zone)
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
            observe(.values(Self.referenceType, zone))
            if let value: T = try fetch(T.self, at: identifier) { return value }
            // Read as if stored, so its references name where it is stored. A type without any needs no reading.
            guard database.schemas[identifier.type]?.referenceNames.isEmpty == false,
                  let json: Data = try? JSONEncoder().encode(defaultValue) else { return defaultValue }
            return database.decode(T.self, from: json, id: identifier, userInfo: try referenceInfo(for: identifier)) ?? defaultValue
        }

        /// Stores `value` under `key` in `zone` and saves it at once, never as a draft, as `UserDefaults.set(_:forKey:)`
        /// saves and `@DataStorage` writes, telling each view reading it without waiting to follow the save.
        ///
        /// ```swift
        /// try context.insert(preferences, forKey: "preferences")
        /// ```
        ///
        /// - Throws: `DatabaseError.schema` when its type is not registered.
        public func insert<T: Codable>(_ value: T, forKey key: String, in zone: Zone = .default) throws(Error) {
            let identifier: Snapshot.ID = try storageID(of: T.self, forKey: key, in: zone)
            let row = Snapshot(value, forKey: key, zone: zone)
            // The same value again, such as a binding set twice, is no change and sends nothing.
            if drafts[identifier] == nil, let saved: Data = try database.rows(where: Database.condition(for: identifier)).first?.json,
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
        /// this context has none of: three statements, however many there are.
        private func fetch<T: Codable & Identifiable>(_ type: T.Type, ids: [T.ID], in zone: Zone) throws(Error) -> [T] where T.ID: Codable & Sendable {
            let identifiers: [Snapshot.ID] = ids.map { Snapshot.ID(type, id: $0, zone: zone) }
            // The saved JSON of each value without a draft, read at once.
            let unsaved: [Snapshot.ID] = identifiers.filter { drafts[$0] == nil }
            var saved: [Snapshot.ID: Data] = [:]
            if !unsaved.isEmpty {
                // From `values` alone, since SQLite before 3.47 reads every row of a view to match a list.
                for row in try database.rows(where: Database.condition(for: unsaved), from: #""values""#) {
                    saved[row.id] = row.json
                }
            }
            // Every value's references at once, sorted out by value, so each decodes only its own.
            // None for a type with only `@Relationships` and `@Relationship` properties, which hold no ids.
            let readsReferences: Bool = database.schemas[String(describing: type)]?.readsReferences == true
            let read = readStamp
            let references: [[String]: [Relationship.Reference]] = readsReferences ? .init(byEnd: try self.references(of: identifiers)) : [:]
            var values: [T] = []
            for identifier in identifiers {
                let json: Data? = drafts[identifier].map { $0.ours.map { Data($0.description.utf8) } } ?? saved[identifier]
                guard let json else { continue }
                var userInfo: [CodingUserInfoKey: any Sendable] = [.holder: identifier.id, .zone: JSONRepresentation(identifier: identifier.zone)]
                if readsReferences {
                    userInfo[.references] = references[[identifier.type, identifier.id], default: []]
                    userInfo[.read] = read
                }
                if let value: T = database.decode(type, from: json, id: identifier, userInfo: userInfo) { values.append(value) }
            }
            return values
        }

        /// The value at `identifier` as this context has it, its draft or else its saved value, decoded as `type` with
        /// its references, or `nil` when it was deleted, there is none, or `type` cannot read it.
        private func fetch<T: Decodable>(_ type: T.Type, at identifier: Snapshot.ID) throws(Error) -> T? {
            let json: Data?
            if let draft: Draft = drafts[identifier] {
                json = draft.ours.map { Data($0.description.utf8) }
            } else {
                json = try database.rows(where: Database.condition(for: identifier)).first?.json
            }
            guard let json else { return nil }
            return database.decode(type, from: json, id: identifier, userInfo: try referenceInfo(for: identifier))
        }

        /// What decoding the value at `identifier` needs to fill its references as this context has them: each one
        /// touching it, its id, its zone, and its type's name, which a value stored under a key names its own.
        private func referenceInfo(for identifier: Snapshot.ID) throws(Error) -> [CodingUserInfoKey: any Sendable] {
            var info: [CodingUserInfoKey: any Sendable] = [.holder: identifier.id, .holderType: identifier.type, .zone: JSONRepresentation(identifier: identifier.zone)]
            // None for a type with only `@Relationships` and `@Relationship` properties, which hold no ids.
            guard database.schemas[identifier.type]?.readsReferences == true else { return info }
            let read = readStamp
            info[.references] = try references(of: identifier)
            info[.read] = read
            return info
        }

        /// When this context reads references now: the database's write count, this context, and its draft count,
        /// taken before the read, so a write during it only makes a later read look again.
        private var readStamp: (changes: Int, context: ObjectIdentifier, drafts: Int) {
            (database.changes, ObjectIdentifier(self), draftChanges)
        }

        /// The values `references` point at now, as `fetch(_:)` reads them, with what the list depends on: the
        /// property's references.
        private func read<T: Codable & Identifiable>(_ references: References<T>) throws(Error) -> Read<T> where T.ID: Codable & Sendable {
            let (holder, ids, dependencies) = try targets(of: references)
            return (try fetch(T.self, ids: ids, in: holder.zone), holder.zone, dependencies)
        }

        /// The value `reference` points at now, as `fetch(_:)` reads it, or none, with what it depends on, as
        /// `read(_:)` reads a list.
        private func read<T: Codable & Identifiable>(_ reference: Reference<T>) throws(Error) -> Read<T> where T.ID: Codable & Sendable {
            guard let source = reference.references.source else { return ([], Zone.default, []) }
            let (holder, ids, dependencies) = try targets(of: reference.references)
            // An element of a list points at its own target while the list holds it, and a property holding one at its
            // newest.
            let target: T.ID? = database.relationships[source.name]?.isMany == true ? reference.id.flatMap { ids.contains($0) ? $0 : nil } : ids.last
            return (try target.map { (id) throws(Error) in try fetch(T.self, ids: [id], in: holder.zone) } ?? [], holder.zone, dependencies)
        }

        /// The ids `references` hold now, drafts included, in the order they were added, the value holding them, and what
        /// they depend on: the property's references, and every reference its zone saves, since the database names a
        /// reference it commits by the reference's own id.
        ///
        /// - Throws: `.schema` when `references` were read from no property pointing at `T`.
        private func targets<T: Identifiable>(of references: References<T>) throws(Error) -> (holder: Snapshot.ID, ids: [T.ID], dependencies: [Dependency]) {
            let holder: Snapshot.ID = try id(of: references)
            guard let source: Relationship.Reference.Path = references.source else { return (holder, [], []) }
            let dependencies: [Dependency] = [.references(source, holder.zone), .values(Self.referenceType, holder.zone)]
            // Read by this context with nothing written or drafted since, they are what reading them again gives.
            if let read = references.read, read.context == ObjectIdentifier(self), read.drafts == draftChanges, read.changes == database.changes {
                return (holder, references.ids, dependencies)
            }
            return (holder, References<T>(try self.references(of: holder), from: source, zone: nil).ids, dependencies)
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
        /// The reference is written in the zone `source` was fetched from, since references never cross zones, or for
        /// a value made in code, the zone this context inserted it in, else `Zone.default`.
        ///
        /// - Throws: `DatabaseError.schema` when `keyPath` is not a `@References` property pointing at
        ///   `Target`, or relates a value to itself through one property.
        public func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, References<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: source[keyPath: keyPath])
        }

        /// Sets the `@Reference` property at `keyPath` of `source` to `target`, replacing what it held.
        public func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Reference<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: source[keyPath: keyPath].references)
        }

        /// Removes `target` from the `@References` property at `keyPath` of `source`, in the zone `source` was
        /// fetched from. Both values stay.
        ///
        /// ```swift
        /// try context.remove(tag, from: note, at: \.tags)
        /// ```
        public func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, References<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try remove(target, from: source[keyPath: keyPath])
        }

        /// Removes `target` from the `@Reference` property at `keyPath` of `source`. Both values stay.
        public func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Reference<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try remove(target, from: source[keyPath: keyPath].references)
        }

        /// Adds `target` to the `@Relationships` property at `keyPath` of `source`, after the others, as
        /// `insert(_:into:at:)` adds to a `@References` property, such as `try context.insert(book, into: shelf, at: \.$books)`.
        public func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Relationships<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: source[keyPath: keyPath].references)
        }

        /// Removes `target` from the `@Relationships` property at `keyPath` of `source`. Both values stay, unless the
        /// property is `.deleteOrphans` and nothing holds `target` when the context saves.
        public func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Relationships<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try remove(target, from: source[keyPath: keyPath].references)
        }

        /// Points the `@Relationship` property at `keyPath` of `source` at `target`, replacing what it held, such as
        /// `try context.insert(folder, into: note, at: \.$folder)`.
        public func insert<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, into source: Source, at keyPath: KeyPath<Source, Related<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try insert(target, into: source[keyPath: keyPath].references)
        }

        /// Removes `target` from the `@Relationship` property at `keyPath` of `source`, when it holds it, as the
        /// `@Relationships` overload does.
        public func remove<Source: Codable & Identifiable, Target: Codable & Identifiable>(
            _ target: Target, from source: Source, at keyPath: KeyPath<Source, Related<Target>>
        ) throws(Error) where Source.ID: Codable & Sendable, Target.ID: Codable & Sendable {
            try remove(target, from: source[keyPath: keyPath].references)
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
        /// let archived: Int = try context.count(Note.self, where: #Predicate { $0.isArchived })
        /// ```
        public func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil, in zone: Zone = .default) throws(Error) -> Int
        where T.ID: Codable & Sendable {
            for dependency in dependencies(of: type, where: predicate, sortBy: [], in: zone) { observe(dependency) }
            return try count(type, where: predicate, observing: zone)
        }

        /// How many values `count(_:where:in:)` counts, observing nothing.
        private func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>?, observing zone: Zone) throws(Error) -> Int where T.ID: Codable & Sendable {
            try database.count(type, where: predicate, drafts: changedDrafts(of: String(describing: type), in: zone), in: zone)
        }

        /// Each draft in `zone` that a query of type `name` reads and that differs from what is saved, as the row
        /// `save()` would write for it, so the query reads them as saved: the values of `name`, each reference with an
        /// end of `name`, which its predicate and its values' relationships read, and the values of each type its
        /// relationships hold, which a predicate such as `$0.$tags.contains { $0.name == "Rock" }` reads. A predicate
        /// never reads the relationships of those, so no other draft is written.
        private func changedDrafts(of name: String, in zone: Zone) -> [Snapshot] {
            let referenceType: String = Self.referenceType
            let related: Set<String> = Set(database.relationships.compactMap { path, pairing in path.hasPrefix(name + ".") ? pairing.target : nil })
            return drafts.compactMap { id, draft in
                guard id.zone == zone, draft.ours != draft.base else { return nil }
                if id.type == referenceType {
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
                return .editing(Snapshot(id: id, json: draft.ours.map { Data($0.description.utf8) }, tag: nil), base: draft.base)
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
            undoManager?.removeAllActions(withTarget: self)
            #endif
        }

        /// Saves every draft for `autosave`, reporting a failure and keeping the drafts, so the next autosave tries again.
        private func saveAutomatically() {
            guard hasChanges else { return }
            do { try save() } catch {
                log(error, "autosave failed, every draft kept")
            }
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
            let referenceType: String = Self.referenceType
            for id in transaction.ids {
                notify(.value(id))
                notify(.values(id.type, id.zone))
                guard let rows: [Snapshot] = try? database.rows(where: Database.condition(for: id)) else { continue }
                let saved: JSONRepresentation? = rows.first?.json.flatMap(JSONRepresentation.init(data:))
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
                guard saved == nil, id.type != referenceType, drafts[id]?.ours == nil else { continue }
                for (key, draft) in drafts where key.type == referenceType && key.zone == id.zone {
                    guard let reference = draft.ours.flatMap({ try? $0.decode(Relationship.Reference.self) }),
                          [reference.source, reference.target].contains(where: { $0.type == id.type && $0.id == id.id }) else { continue }
                    drafts[key] = nil
                    changed(key, from: draft.ours, to: nil)
                }
            }
        }

        /// Adds `target` to the property `references` were read from, as the public overloads describe.
        private func insert<Target: Codable & Identifiable>(_ target: Target, into references: References<Target>) throws(Error)
        where Target.ID: Codable & Sendable {
            let sourceID: Snapshot.ID = try id(of: references)
            let zone: Zone = sourceID.zone
            let found = try Database.reference(from: sourceID, at: references.source?.path,
                                               to: Snapshot.ID(Target.self, id: target.id, zone: zone), following: database.relationships)
            // A value this context has none of, being new or deleted here or elsewhere, comes back as it was read.
            let sourceIsHere: Bool
            if let draft: Draft = drafts[sourceID] { sourceIsHere = draft.ours != nil } else {
                sourceIsHere = try database.rows(where: Database.condition(for: sourceID)).first?.json != nil
            }
            if !sourceIsHere, let holder = references.holder { write(JSONRepresentation(identifier: holder), to: sourceID) }
            if try fetch(Target.self, at: Snapshot.ID(Target.self, id: target.id, zone: zone)) == nil { insert(target, in: zone) }
            // Added already, so it keeps its timestamp and its place.
            guard try !self.references(of: sourceID).contains(where: { $0.id == found.reference.id }) else { return }
            // Each side holding one value lets go of the one it held, such as the note's old folder.
            for end in found.replacing {
                for old in try self.references(of: end.value) where old.source == end.path || old.target == end.path {
                    write(nil, to: Relationship.Reference.self, id: old.id, in: zone)
                }
            }
            insert(found.reference, in: zone)
        }

        /// Removes `target` from the property `references` were read from, as the public overloads describe.
        private func remove<Target: Codable & Identifiable>(_ target: Target, from references: References<Target>) throws(Error)
        where Target.ID: Codable & Sendable {
            let sourceID: Snapshot.ID = try id(of: references)
            let found = try Database.reference(from: sourceID, at: references.source?.path,
                                               to: Snapshot.ID(Target.self, id: target.id, zone: sourceID.zone), following: database.relationships)
            write(nil, to: Relationship.Reference.self, id: found.reference.id, in: sourceID.zone)
        }

        /// The value `references` belong to, in the zone it was fetched from, or for one made in code, the zone this
        /// context inserted it in, else `Zone.default`.
        ///
        /// - Throws: `.schema` when `references` were read from no property pointing at `T`.
        private func id<T: Identifiable>(of references: References<T>) throws(Error) -> Snapshot.ID {
            guard let source = references.source, database.relationships[source.name]?.target == String(describing: T.self) else {
                throw .schema("\(references.source?.name ?? "These references") is not a @Reference or @References property pointing at \(T.self).")
            }
            if let zone: Zone = references.zone.flatMap({ try? $0.decode(Zone.self) }) {
                return Snapshot.ID(type: source.type, stored: source.id, zone: zone)
            }
            // A value made in code knows no zone, so it is where this context holds it, such as `insert(_:in:)` put it.
            let zones: [Zone] = drafts.compactMap { key, draft in key.type == source.type && key.id == source.id && draft.ours != nil ? key.zone : nil }
            return Snapshot.ID(type: source.type, stored: source.id, zone: zones.count == 1 ? zones[0] : Zone.default)
        }

        /// Every reference touching the value `id`, from its own properties or as a one-sided reference's target: its
        /// saved references as its drafted references change them.
        func references(of id: Snapshot.ID) throws(Error) -> [Relationship.Reference] {
            try references(of: [id])
        }

        /// Every reference touching any of `ids`, all in one zone, as `references(of:)` reads one value's.
        func references(of ids: [Snapshot.ID]) throws(Error) -> [Relationship.Reference] {
            guard let zone: Zone = ids.first?.zone else { return [] }
            let type: String = String(describing: Relationship.Reference.self)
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
                database.decode(type, from: saved, id: identifier, userInfo: [:]).flatMap { Snapshot($0, zone: zone).json.flatMap(JSONRepresentation.init(data:)) }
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
            guard old != json, let undoManager else { return }
            // Undoing writes `old` back, merged onto whatever the value holds by then, so a key changed since, such as
            // by another device, keeps that change. Writing it registers the redo, as the manager is undoing.
            undoManager.registerUndo(withTarget: self) { context in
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
        /// reference changes the properties holding it, and the values at both ends that carry their references.
        private func changed(_ identifier: Snapshot.ID, from old: JSONRepresentation?, to new: JSONRepresentation?) {
            guard old != new else { return }
            // A `Draft` changes in place, which `drafts` never sees.
            draftChanges &+= 1
            notify(.drafts)
            let zone: Zone = identifier.zone
            guard identifier.type == Self.referenceType else {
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
                // A value carries its references only through `@Reference` and `@References`, so one with only
                // `@Relationships` and `@Relationship` properties reads the same.
                if database.schemas[end.type]?.readsReferences != false {
                    notify(.value(Snapshot.ID(type: end.type, stored: end.id, zone: zone)))
                    notify(.property(nil, of: end.type, zone))
                }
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
            let saved: Data? = (try? database.rows(where: Database.condition(for: identifier)))?.first?.json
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
    }

    /// A read's values, the zone they are in, and what they depend on as a list, apart from each value itself.
    typealias Read<T> = (values: [T], zone: Zone, dependencies: [Dependency])

    /// The type name references are stored under.
    static var referenceType: String { String(describing: Relationship.Reference.self) }

    /// The key path a view observes `dependency` through, one for each, never read for its value, which `versions`
    /// keeps.
    private nonisolated subscript(changes dependency: Dependency) -> Int { 0 }

    /// Observes `dependency` for the view reading it, as an `@Observable` property's getter does.
    private func observe(_ dependency: Dependency) {
        access(keyPath: \.[changes: dependency])
    }

    /// Tells each view that observed `dependency` that it changed, as an `@Observable` property's setter does.
    private func notify(_ dependency: Dependency) {
        withMutation(keyPath: \.[changes: dependency]) {
            versions[dependency, default: 0] += 1
        }
    }

    /// `read`'s values, observing what the list depends on and each value.
    private func observing<T: Identifiable>(_ read: Read<T>) -> [T] where T.ID: Codable & Sendable {
        for dependency in read.dependencies { observe(dependency) }
        for value in read.values { observe(.value(Database.Snapshot.ID(T.self, id: value.id, zone: read.zone))) }
        return read.values
    }

    /// What a query on the values of `type` in `zone` depends on as a list: which values there are, every reference
    /// when each value carries its references or the predicate tests one, and each property `predicate` and `sortBy` read, or any property when one cannot be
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
        // Each related type's values the predicate reads, such as `Tag`'s `name` for `$0.$tags.contains { $0.name == "Rock" }`.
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
        // Every reference, when each value carries its references, or the predicate tests one, or reads what cannot be
        // named. A type with only `@Relationships` and `@Relationship` properties carries none.
        let schema: JSONSchema? = database.schemas[name]
        let readsReferences: Bool = schema?.readsReferences != false || properties.contains(nil)
            || !properties.isDisjoint(with: (schema?.referenceNames ?? []).map(Optional.some))
        return [.values(name, zone)] + (readsReferences ? [.values(Self.referenceType, zone)] : [])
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
    /// long as the database.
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
        if let limit, values.count == limit { observed.count = try count(type, where: predicate, observing: zone) }
        return observed
    }

    func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone given: Zone?) throws(DatabaseError) -> (value: T, stamp: Stamp)?
    where T.ID: Codable & Sendable {
        let identifier = Database.Snapshot.ID(type, id: id, zone: given ?? .default)
        guard let value: T = try fetch(type, at: identifier) else { return nil }
        return (value, stamp([.value(identifier)]))
    }

    func fetch<Target: Codable & Identifiable>(_ references: References<Target>) throws(DatabaseError) -> Observed<Target> where Target.ID: Codable & Sendable {
        observed(try read(references))
    }

    func observe<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone given: Zone?) throws(DatabaseError) -> Observed<T>
    where T.ID: Codable & Sendable {
        let identifier = Database.Snapshot.ID(type, id: id, zone: given ?? .default)
        let value: T? = try fetch(type, at: identifier)
        let stamp: Stamp = stamp([.value(identifier)])
        return Observed(values: value.map { [$0] } ?? [], count: value == nil ? 0 : 1, stamp: stamp, stamps: value == nil ? [] : [stamp])
    }

    func fetch<Target: Codable & Identifiable>(_ reference: Reference<Target>) throws(DatabaseError) -> Observed<Target> where Target.ID: Codable & Sendable {
        observed(try read(reference))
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
    func apply<Target: Codable & Identifiable>(_ difference: CollectionDifference<Target>, to references: References<Target>) throws(DatabaseError)
    where Target.ID: Codable & Sendable {
        for case .remove(_, let target, _) in difference.removals {
            try remove(target, from: references)
        }
        for case .insert(_, let target, _) in difference.insertions {
            try insert(target, into: references)
        }
    }

    func zone<Target: Identifiable>(of references: References<Target>) throws(DatabaseError) -> Zone {
        try id(of: references).zone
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
        errorHandler?(error)
    }

    /// `read` with what the list depends on, and each value its own id, as they are now.
    private func observed<T: Identifiable>(_ read: Read<T>) -> Observed<T> where T.ID: Codable & Sendable {
        Observed(values: read.values, count: read.values.count, stamp: stamp(read.dependencies),
                 stamps: read.values.map { stamp([.value(Database.Snapshot.ID(T.self, id: $0.id, zone: read.zone))]) })
    }

    /// Each of `dependencies` with how many times it has changed.
    private func stamp(_ dependencies: [Dependency]) -> Stamp {
        Dictionary(dependencies.map { (AnyHashable($0), versions[$0, default: 0]) }) { first, _ in first }
    }
}
