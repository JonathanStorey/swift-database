#if canImport(SwiftUI)
public import Foundation
public import SwiftUI
#else
import Foundation
#endif

extension RecordsContext {
    /// `value` as this context has it now, read again in `zone` when anything `stamp` names changed since, observing it
    /// for the view reading it, or `nil` when it did not change or is gone.
    func current<Value: Codable & Identifiable>(_ value: Value, stamp: Stamp, zone: Zone?) -> Value? where Value.ID: Codable & Sendable {
        guard !isCurrent(stamp, observing: true) else { return nil }
        return (try? fetch(Value.self, id: value.id, zone: zone))??.value
    }
}

/// A context `@Records`, `@References` and `@Reference` read and change without knowing its server: `@Records` gives
/// each zone, `nil` for `Zone.default`, and `@References` and `@Reference` give their property's address, which keeps
/// the value it belongs to and the zone it was fetched from.
///
/// Its reads observe nothing. Each gives what it depends on as a ``Stamp``, which a view observes, all of it or the
/// list's part, with `isCurrent(_:observing:)`.
@MainActor protocol RecordsContext: AnyObject, Sendable {
    /// The first `limit` values of `type` in `zone` that `predicate` accepts, sorted by `sortBy`, and how many it
    /// accepts in all, as `fetch` and `count` give them.
    func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>?, sortBy: [SortDescriptor<T>], limit: Int?, zone: Zone?
    ) throws(DatabaseError) -> Observed<T> where T.ID: Codable & Sendable
    /// The value of `type` with `id` in `zone` as `Context.fetch(_:id:)` reads it, and what it depends on, or `nil` when
    /// there is none.
    func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone: Zone?) throws(DatabaseError) -> (value: T, stamp: Stamp)?
    where T.ID: Codable & Sendable
    /// What the query `fetch(_:where:sortBy:limit:zone:)` runs for `predicate` is, as SQLite reads it: its condition and
    /// each constant it binds, equal for two predicates that select the same values, or `nil` when SQLite cannot run it.
    func query<T: Decodable>(_ type: T.Type, where predicate: Predicate<T>?, zone: Zone?) -> [String]?
    /// The value of `type` with `id` in `zone`, as `@Record` reads it: observed even while there is none, so the view
    /// shows it once it is inserted.
    func observe<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone: Zone?) throws(DatabaseError) -> Observed<T>
    where T.ID: Codable & Sendable
    func insert<T: Codable & Identifiable>(_ value: T, zone: Zone?) throws(DatabaseError) where T.ID: Codable & Sendable
    func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone: Zone?) throws(DatabaseError) where T.ID: Codable & Sendable
    /// The values the property at `address` points at, as `Context.fetch(_:)` reads them: afresh, drafts included.
    func fetch<Target: Codable & Identifiable>(_ address: Relationship.Address, of type: Target.Type) throws(DatabaseError) -> Observed<Target>
    where Target.ID: Codable & Sendable
    /// Changes the property at `address` as `difference` changes its targets.
    func apply<Target: Codable & Identifiable>(_ difference: CollectionDifference<Target>, to address: Relationship.Address) throws(DatabaseError)
    where Target.ID: Codable & Sendable
    /// The value stored under `key` in `zone`, or `defaultValue`, as `Context.fetch(forKey:default:)` reads it,
    /// observing it, since it is one value.
    func fetch<T: Codable>(forKey key: String, default defaultValue: T, zone: Zone?) throws(DatabaseError) -> T
    /// Saves `value` under `key` in `zone` at once, as `Batch.insert(_:forKey:in:)` does, telling each view reading it.
    func insert<T: Codable>(_ value: T, forKey key: String, zone: Zone?) throws(DatabaseError)
    /// The zone of the value holding the property at `address`, as `zone:` takes it.
    func zone(of address: Relationship.Address) throws(DatabaseError) -> Zone
    /// Whether nothing `stamp` names changed since it was read, observing each part for the view reading it when
    /// `observing`.
    func isCurrent(_ stamp: Stamp, observing: Bool) -> Bool
    /// Reports `error`, caught doing what `text` says, as `Database.log(_:_:)` does: a mistake in the app's code as an
    /// Xcode runtime warning, anything else in the log.
    func log(_ error: DatabaseError, _ text: String)
    /// What hears each error `log(_:_:)` reports, as each shown view's `onDatabaseError(perform:)` adds it, the last one
    /// hearing it.
    var errorHandlers: [(view: UUID, action: (DatabaseError) -> Void)] { get set }
    #if canImport(Darwin)
    /// Where the context records each change so it can be undone, as `databaseUndo(_:)` sets it.
    var undoManager: UndoManager? { get set }
    #endif
}

/// What a read depended on, each part with how many times it had changed then, which only the context that read it
/// understands, so a view that kept the read can ask whether it still holds.
typealias Stamp = [AnyHashable: Int]

/// Values a context read for a view, with what they depend on: as a list, which values there are and in what order,
/// and apart, each value itself, so a later body run reads again only what changed.
struct Observed<Value> {
    /// The values, in order.
    var values: [Value] = []
    /// How many values there are, loaded or not.
    var count: Int = 0
    /// What the list depends on.
    var stamp: Stamp = [:]
    /// What each value depends on, in the order of `values`.
    var stamps: [Stamp] = []
}

/// What a `@Records` or `@References` or `@Reference` property read last, which its view keeps, so a body run reads again only what
/// changed since: the whole list when which values there are may have changed, or else each value that changed.
@MainActor final class LastRead<Value: Codable & Identifiable> where Value.ID: Codable & Sendable {
    /// The context it was read from, kept so another context never matches it.
    private var context: (any RecordsContext)?
    /// What it was read for, as the property and its view name it.
    private var key: AnyHashable?
    /// The values read, as changed since.
    private(set) var observed: Observed<Value>?

    /// Nothing read yet, made wherever the view's state is made.
    nonisolated init() {}

    /// The values `fetch` reads from `context` for `key`, in `zone`: those read last, each changed one read again, while
    /// the list's dependencies hold, or else `fetch`'s afresh. The view observes the list, and each value too with
    /// `observingValues`, which a list leaving its values to its rows does without.
    func read(
        from context: any RecordsContext, for key: AnyHashable, zone: Zone?, observingValues: Bool,
        fetch: (any RecordsContext) throws(DatabaseError) -> Observed<Value>
    ) throws(DatabaseError) -> Observed<Value> {
        if self.context === context, self.key == key, var observed, context.isCurrent(observed.stamp, observing: true) {
            for index in observed.values.indices where !context.isCurrent(observed.stamps[index], observing: observingValues) {
                // Gone, it stays until the list's own dependencies refresh it.
                guard let (value, stamp) = try context.fetch(Value.self, id: observed.values[index].id, zone: zone) else { continue }
                observed.values[index] = value
                observed.stamps[index] = stamp
            }
            self.observed = observed
            return observed
        }
        self.observed = nil
        let observed: Observed<Value> = try fetch(context)
        // Read now, so each part is current, and observed only for the view.
        _ = context.isCurrent(observed.stamp, observing: true)
        if observingValues {
            for stamp in observed.stamps { _ = context.isCurrent(stamp, observing: true) }
        }
        self.context = context
        self.key = key
        self.observed = observed
        return observed
    }
}

#if canImport(SwiftUI)
/// The values of `Value` a view shows, fetched from the context in the environment each time the body reads them, as
/// SwiftData's `@Query`: drafts included, sorted by `sortBy`, and loaded `batchSize` at a time.
///
/// ```swift
/// @Records(where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)]) private var notes: [Note]
///
/// @Records private var matches: [Note]
/// init(search: String) { _matches = Records(where: #Predicate { $0.title.contains(search) }) }
/// ```
///
/// The values are read-only. `$notes` is a ``Records/Collection`` that inserts, deletes and loads more through the
/// context, and `ForEach($notes) { $note in … }` hands each row a `Binding` that edits its note as a draft.
///
/// The view keeps what it read and refreshes only when that changes: `notes` when a note is added or deleted, when an
/// edit touches a property `predicate` or `sortBy` reads, or when a note it shows changes, which reads that note again
/// rather than the list. `$notes` leaves each note to its row, so a row that reads its note through `$notes`, such as
/// through a `Binding`, refreshes alone, and the list's body runs only when which notes it holds may change. A
/// database transaction refreshes every list of the types it touched.
///
/// The context is the one the nearest `database` or `databaseContext` modifier put in the environment. Without one,
/// as in a preview without the modifier, there are no values and changes go nowhere, which is a runtime warning. The
/// zone is the one `in:` names, else the one the nearest `databaseZone(_:)` put in the environment, else `Zone.default`.
@MainActor @propertyWrapper
public struct Records<Value: Codable & Identifiable>: DynamicProperty where Value.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    @Environment(\.databaseZone) private var environmentZone: Zone
    /// How many batches are loaded, and the query they were loaded for, kept as long as the view, so a new query, such
    /// as a new search, starts again from one batch.
    @State private var batches: (query: AnyHashable?, count: Int) = (nil, 1)
    /// What the property read last, kept as long as the view.
    @State private var last = LastRead<Value>()
    /// New with each `init`, which keys what is read when the context cannot say what the query is.
    private let made: UUID = UUID()
    private let predicate: Predicate<Value>?
    private let sortBy: [SortDescriptor<Value>]
    private let batchSize: Int?
    /// The zone `in:` named, or `nil` for the environment's `databaseZone`.
    private let zone: Zone?

    /// The values loaded, observing each.
    public var wrappedValue: [Value] {
        collection(observingValues: true).observed.values
    }

    /// The values loaded, with what it takes to change them and load more, observing which values they are and leaving
    /// each value to whoever reads it.
    public var projectedValue: Collection {
        collection(observingValues: false)
    }

    /// The values loaded, as `Collection` reads them through `last`, observing each value too with `observingValues`.
    ///
    /// The read is keyed by what the query is: its SQL, the sort, the batch size and the zone. A parent's body that
    /// makes this property again with an equal query, such as on every keystroke of an unrelated field, keeps what was
    /// read, and a changed query reads afresh from one batch.
    private func collection(observingValues: Bool) -> Collection {
        let zone: Zone = zone ?? environmentZone
        let query: AnyHashable = context?.query(Value.self, where: predicate, zone: zone)
            .map { AnyHashable([AnyHashable($0), AnyHashable(sortBy), AnyHashable(batchSize), AnyHashable(zone)]) } ?? AnyHashable(made)
        let batches: State<(query: AnyHashable?, count: Int)> = _batches
        let count: Int = batches.wrappedValue.query == query ? batches.wrappedValue.count : 1
        return Collection(where: predicate, sortBy: sortBy, batchSize: batchSize, zone: zone, batches: count, context: context,
                          last: last, key: query, observingValues: observingValues) { batches.wrappedValue = (query, $0) }
    }

    /// The values of `Value` in the environment's `databaseZone` that `predicate` accepts, sorted by `sortBy`, loaded
    /// `batchSize` at a time, or all at once without a batch size, as `Context.fetch(_:where:sortBy:offset:limit:in:)`
    /// reads them.
    public init(where predicate: Predicate<Value>? = nil, sortBy: [SortDescriptor<Value>] = [], batchSize: Int? = nil) {
        self.predicate = predicate
        self.sortBy = sortBy
        self.batchSize = batchSize
        zone = nil
    }

    /// The values of `Value` in `zone`, such as a shared zone, whatever the environment's `databaseZone`, as
    /// `init(where:sortBy:batchSize:)` reads that zone's.
    public init(where predicate: Predicate<Value>? = nil, sortBy: [SortDescriptor<Value>] = [], batchSize: Int? = nil, in zone: Zone) {
        self.predicate = predicate
        self.sortBy = sortBy
        self.batchSize = batchSize
        self.zone = zone
    }
}

extension Records {
    /// The values a `@Records` property fetches, as `FetchedResults` is for `@FetchRequest`, and its `$`: read-only, in
    /// `sortBy` order, and able to change them through the context they came from.
    ///
    /// ```swift
    /// @Records(where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)], batchSize: 50) private var notes: [Note]
    ///
    /// List {
    ///     ForEach($notes) { note in
    ///         Text(note.title)
    ///             .onAppear { if note.id == $notes.last?.id { $notes.loadMore() } }
    ///     }
    ///     .onDelete { try? $notes.delete(atOffsets: $0) }
    /// }
    /// Button("New") { $notes.insert(Note()) }
    /// ```
    ///
    /// Its values are what the context had when the view's body read them, drafts included. Each change goes to the
    /// context as a draft, which the next read shows, wherever `sortBy` puts it.
    ///
    /// With a `batchSize`, the values load a batch at a time, for a list that loads more as it scrolls. They are always
    /// the first values in order, so the rows already shown keep their places as `loadMore()` adds a batch, and a value
    /// inserted or deleted elsewhere shifts the rest by one rather than across a batch. Every read fetches them all
    /// again and counts them all, so its cost grows with the batches loaded. The view keeps how many are loaded for its
    /// query, so a new predicate, such as a new search, starts again from one batch.
    public struct Collection: RandomAccessCollection {
        /// The values loaded, as the body read them, with what each depends on.
        let observed: Observed<Value>
        /// How many values there are, loaded or not, as `Context.fetchCount(_:where:)` counts them, so that `count` below it
        /// means `loadMore()` may show more. Without a `batchSize`, every value is loaded, so it is `count`. A stored
        /// value the type cannot decode is counted and never loaded, so `count` stays below it.
        ///
        /// ```swift
        /// if $notes.count < $notes.totalCount { ProgressView() }
        /// ```
        public var totalCount: Int {
            // Never below what loaded, should another task's save land between the fetch and the count.
            Swift.max(observed.count, observed.values.count)
        }
        /// How many batches are loaded, at least 1.
        private let batches: Int
        /// How many values each batch reads, or `nil` when every value is loaded.
        private let batchSize: Int?
        /// The context the values came from and each change goes to, or `nil` when no `database` modifier put one in
        /// the environment, as in a preview without one.
        private let context: (any RecordsContext)?
        /// The zone the values are in, or `nil` for `Zone.default`.
        private let zone: Zone?
        /// Asks the view to load this many batches.
        private let load: @MainActor (Int) -> Void

        /// The first `batches` batches of the values of `Value` in `zone` that `predicate` accepts, sorted by `sortBy`,
        /// as `context` has them, read through `last`, which keeps them for `key`, so a body run reads again only what
        /// changed, and observing each value too with `observingValues`. A fetch that fails, such as one whose predicate
        /// SQLite cannot run, shows no values and is an Xcode runtime warning, as SwiftData's `@Query` does, and without a context there
        /// are none.
        @MainActor init(
            where predicate: Predicate<Value>?, sortBy: [SortDescriptor<Value>], batchSize: Int?, zone: Zone?, batches: Int,
            context: (any RecordsContext)?, last: LastRead<Value>, key: AnyHashable, observingValues: Bool,
            load: @escaping @MainActor (Int) -> Void
        ) {
            // A batch holds at least one value, so a size below 1 reads as 1.
            let batches: Int = Swift.max(batches, 1)
            let limit: Int? = batchSize.map { Swift.max($0, 1) * batches }
            var observed = Observed<Value>()
            if let context {
                do {
                    observed = try last.read(from: context, for: [key, AnyHashable(batches)], zone: zone, observingValues: observingValues) {
                        (context) throws(DatabaseError) in
                        try context.fetch(Value.self, where: predicate, sortBy: sortBy, limit: limit, zone: zone)
                    }
                } catch {
                    context.log(error, "@Records could not fetch \(Value.self)")
                }
            }
            self.observed = observed
            self.batches = batches
            self.batchSize = batchSize.map { Swift.max($0, 1) }
            self.context = context
            self.zone = zone
            self.load = load
        }

        public var startIndex: Int { observed.values.startIndex }

        public var endIndex: Int { observed.values.endIndex }

        /// The value at `position` as the context has it now, read again when it changed since the body read the list,
        /// and observed for whoever reads it, such as a row.
        public subscript(position: Int) -> Value {
            // Views read it on the main actor, which a collection's requirements cannot say.
            nonisolated(unsafe) var value: Value = observed.values[position]
            guard let context else { return value }
            nonisolated(unsafe) let stamp: Stamp = observed.stamps[position]
            let zone: Zone? = zone
            MainActor.assumeIsolated {
                if let fresh: Value = context.current(value, stamp: stamp, zone: zone) { value = fresh }
            }
            return value
        }

        /// Loads one more batch, or does nothing once every stored value was read, so a last row that appears again
        /// loads nothing. A value the type cannot decode is read and left out, so it ends neither a batch nor the
        /// loading, though `totalCount` counts it.
        @MainActor public func loadMore() {
            if let batchSize, batchSize * batches < totalCount { load(batches + 1) }
        }

        /// Drafts `value` in the context, in this list's zone, as `Context.insert(_:)` does. It shows wherever `sortBy`
        /// puts it, which may be past the values loaded.
        @MainActor public func insert(_ value: Value) {
            guard let context else {
                return Database<Local>.warn("@Records has no context, so \(Value.self) was not inserted. Give the view a database modifier.")
            }
            do { try context.insert(value, zone: zone) } catch {
                context.log(error, "@Records could not insert \(Value.self)")
            }
        }

        /// Deletes `value` from this list's zone, following each delete rule, as `Context.delete(_:)` does, or without
        /// a context, deletes nothing, which is a runtime warning.
        @MainActor public func delete(_ value: Value) throws(DatabaseError) {
            guard let context else {
                return Database<Local>.warn("@Records has no context, so \(Value.self) was not deleted. Give the view a database modifier.")
            }
            try context.delete(Value.self, id: value.id, zone: zone)
        }

        /// Deletes the values at `offsets`, as `delete(_:)` deletes each, for `onDelete`.
        @MainActor public func delete(atOffsets offsets: IndexSet) throws(DatabaseError) {
            for value in offsets.map({ observed.values[$0] }) {
                try delete(value)
            }
        }

        /// A binding to the value at `position`, which reads it as the subscript does and drafts each edit, as
        /// `insert(_:)` does.
        @MainActor func binding(at position: Int) -> Binding<Value> {
            Binding(get: { @MainActor in self[position] }, set: { @MainActor (value: Value) in insert(value) })
        }
    }
}

extension ForEach where Content: View {
    /// A view for each value `records` loaded, given a binding that edits it as a draft, as SwiftUI's own `ForEach`
    /// does for a `Binding` to a collection.
    ///
    /// ```swift
    /// ForEach($notes) { $note in TextField("Title", text: $note.title) }
    /// ```
    ///
    /// Each row reads its value through its binding, so an edit refreshes that row alone, not the list.
    @MainActor public init<Value>(_ records: Records<Value>.Collection, @ViewBuilder content: @escaping (Binding<Value>) -> Content)
    where Data == [Value.ID], ID == Value.ID {
        // Identified by id alone, so laying out the rows reads no value.
        let ids: [Value.ID] = records.observed.values.map(\.id)
        let positions: [Value.ID: Int] = Dictionary(zip(ids, ids.indices)) { first, _ in first }
        self.init(ids, id: \.self) { id in content(records.binding(at: positions[id] ?? 0)) }
    }
}

extension EnvironmentValues {
    /// The context `@Records` reads: the one the nearest `database` or `databaseContext` modifier put in the environment.
    @Entry var recordsContext: (any RecordsContext)? = nil
    /// The zone `@Records` and `@DataStorage` read when they name none, as the nearest `databaseZone(_:)` set it, or
    /// `Zone.default`. A view passes it to its own context calls with `in:`.
    ///
    /// ```swift
    /// @Environment(\.databaseZone) private var zone
    ///
    /// Button("New Note") { context.insert(Note(), in: zone) }
    /// ```
    @Entry public var databaseZone: Zone = .default
}
#endif
