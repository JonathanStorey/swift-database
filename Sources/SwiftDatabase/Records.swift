public import Foundation
#if canImport(SwiftUI)
public import SwiftUI
#endif

/// The values a `@Records` property fetches, as `FetchedResults` is for `@FetchRequest`: read-only, in `sortBy` order,
/// and able to change them through the context they came from.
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
/// inserted or deleted elsewhere shifts the rest by one rather than across a batch. Every read fetches them all again
/// and counts them all, so its cost grows with the batches loaded. The view keeps how many are loaded, so a new
/// predicate, such as a new search, keeps them: give the view a new identity with `.id(search)` to start again from
/// one batch.
public struct FetchedRecords<Value: Codable & Identifiable>: RandomAccessCollection where Value.ID: Codable & Sendable {
    /// The values loaded, in order.
    let elements: [Value]
    /// How many values there are, loaded or not, as `Context.count(_:where:)` counts them, so that `count` below it
    /// means `loadMore()` shows more. Without a `batchSize`, every value is loaded, so it is `count`.
    ///
    /// ```swift
    /// if $notes.count < $notes.totalCount { ProgressView() }
    /// ```
    public let totalCount: Int
    /// How many batches are loaded, at least 1.
    private let batches: Int
    /// The context the values came from and each change goes to, or `nil` when no `database` modifier put one in the
    /// environment, as in a preview without one.
    private let context: (any RecordsContext)?
    /// The zone the values are in, or `nil` for the context's own `zone`.
    private let zone: (any Sendable)?
    /// Asks the view to load this many batches.
    private let load: @MainActor (Int) -> Void

    /// The first `batches` batches of `batchSize` values of `Value` in `zone` that `predicate` accepts, sorted by
    /// `sortBy`, as `context` has them, or every one of them without a batch size.
    ///
    /// A fetch that fails, such as one whose predicate SQLite cannot run, is logged and shows no values, as SwiftData's
    /// `@Query` does.
    @MainActor init(
        where predicate: Predicate<Value>?, sortBy: [SortDescriptor<Value>], batchSize: Int?, zone: (any Sendable)?, batches: Int,
        context: (any RecordsContext)?, load: @escaping @MainActor (Int) -> Void
    ) {
        let batches: Int = Swift.max(batches, 1)
        self.batches = batches
        self.context = context
        self.zone = zone
        self.load = load
        // A batch holds at least one value, so a size below 1 reads as 1.
        var shown: Int = .max
        if let batchSize { shown = Swift.max(batchSize, 1) * batches }
        var elements: [Value] = []
        var total: Int = 0
        if let context {
            do {
                (elements, total) = try context.fetch(Value.self, where: predicate, sortBy: sortBy, limit: shown == .max ? nil : shown, zone: zone)
            } catch {
                context.log("@Records could not fetch \(Value.self): \(error)")
            }
        }
        self.elements = elements
        // Never below what loaded, should another task's save land between the fetch and the count.
        totalCount = Swift.max(total, elements.count)
    }

    public var startIndex: Int { elements.startIndex }

    public var endIndex: Int { elements.endIndex }

    public subscript(position: Int) -> Value { elements[position] }

    /// Loads one more batch, or does nothing once every value is loaded, so a last row that appears again loads nothing.
    @MainActor public func loadMore() {
        if count < totalCount { load(batches + 1) }
    }

    /// Drafts `value` in the context, in this list's zone, as `Context.insert(_:)` does. It shows wherever `sortBy`
    /// puts it, which may be past the values loaded.
    @MainActor public func insert(_ value: Value) {
        do { try context?.insert(value, zone: zone) } catch {
            context?.log("@Records could not insert \(Value.self): \(error)")
        }
    }

    /// Deletes `value` from this list's zone, following each delete rule, as `Context.delete(_:)` does.
    @MainActor public func delete(_ value: Value) throws(DatabaseError) {
        try context?.delete(Value.self, id: value.id, zone: zone)
    }

    /// Deletes the values at `offsets`, as `delete(_:)` deletes each, for `onDelete`.
    @MainActor public func delete(atOffsets offsets: IndexSet) throws(DatabaseError) {
        for value in offsets.map({ elements[$0] }) {
            try delete(value)
        }
    }
}

/// A context `@Records` and `@Referenced` read and change without knowing its server, so each zone comes as
/// `any Sendable`, `nil` for the context's own `zone` or a zone the context checks is its server's, or as the
/// `JSONRepresentation` a fetched value's references keep, `nil` for a value made in code.
@MainActor protocol RecordsContext: AnyObject, Sendable {
    /// The first `limit` values of `type` in `zone` that `predicate` accepts, sorted by `sortBy`, and how many it
    /// accepts in all, as `fetch` and `count` give them.
    func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>?, sortBy: [SortDescriptor<T>], limit: Int?, zone: (any Sendable)?
    ) throws(DatabaseError) -> (values: [T], count: Int) where T.ID: Codable & Sendable
    func insert<T: Codable & Identifiable>(_ value: T, zone: (any Sendable)?) throws(DatabaseError) where T.ID: Codable & Sendable
    func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, zone: (any Sendable)?) throws(DatabaseError) where T.ID: Codable & Sendable
    /// The values of `type` the `@Reference` or `@References` property at `keyPath` of `root` points at, in the order
    /// they were added, as the context has them now.
    func fetch<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ type: Target.Type, at keyPath: PartialKeyPath<Root>, of root: Root, zone: JSONRepresentation?
    ) throws(DatabaseError) -> [Target] where Root.ID: Codable & Sendable, Target.ID: Codable & Sendable
    /// As `Context.insert(_:into:at:)`, saying whether the reference was not there already.
    @discardableResult
    func insert<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ target: Target, into root: Root, at keyPath: PartialKeyPath<Root>, zone: JSONRepresentation?
    ) throws(DatabaseError) -> Bool where Root.ID: Codable & Sendable, Target.ID: Codable & Sendable
    /// As `Context.remove(_:from:at:)`.
    func remove<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ target: Target, from root: Root, at keyPath: PartialKeyPath<Root>, zone: JSONRepresentation?
    ) throws(DatabaseError) where Root.ID: Codable & Sendable, Target.ID: Codable & Sendable
    func log(_ text: String)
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
/// The values are read-only. `$notes` is a ``FetchedRecords`` that inserts, deletes and loads more through the
/// context. It keeps no copy: the body runs again exactly when a draft, the database or the context's `zone` changes,
/// which is when a fetch must run anyway. So read `notes` or `$notes` once in a body, since each read fetches.
///
/// The context is the one the nearest `database` modifier put in the environment. Without one, as in a preview
/// without the modifier, there are no values and changes go nowhere.
@MainActor @propertyWrapper
public struct Records<Value: Codable & Identifiable>: DynamicProperty where Value.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// How many batches are loaded, kept as long as the view.
    @State private var batches: Int = 1
    private let predicate: Predicate<Value>?
    private let sortBy: [SortDescriptor<Value>]
    private let batchSize: Int?
    /// The zone the values are in, or `nil` for the context's own `zone`, which a view follows as it changes.
    private let zone: (any Sendable)?

    /// The values loaded.
    public var wrappedValue: [Value] {
        projectedValue.elements
    }

    /// The values loaded, with what it takes to change them and load more.
    public var projectedValue: FetchedRecords<Value> {
        let batches: State<Int> = _batches
        return FetchedRecords(where: predicate, sortBy: sortBy, batchSize: batchSize, zone: zone, batches: batches.wrappedValue, context: context) { batches.wrappedValue = $0 }
    }

    /// The values of `Value` in the context's `zone` that `predicate` accepts, sorted by `sortBy`, loaded `batchSize`
    /// at a time, or all at once without a batch size, as `Context.fetch(_:where:sortBy:offset:limit:)` reads them.
    public init(where predicate: Predicate<Value>? = nil, sortBy: [SortDescriptor<Value>] = [], batchSize: Int? = nil) {
        self.predicate = predicate
        self.sortBy = sortBy
        self.batchSize = batchSize
        zone = nil
    }

    /// The values of `Value` in `zone`, whatever the context's `zone`, as `init(where:sortBy:batchSize:)` reads them.
    ///
    /// `zone` must be the server's `Zone` type, which only the context knows, so a zone of another type shows no
    /// values and logs why.
    public init<Zone: Hashable & Codable & Sendable>(where predicate: Predicate<Value>? = nil, sortBy: [SortDescriptor<Value>] = [], batchSize: Int? = nil, in zone: Zone) {
        self.predicate = predicate
        self.sortBy = sortBy
        self.batchSize = batchSize
        // Boxed as itself, so a `nil` zone, such as `String?.none`, stays the server's default zone.
        self.zone = .some(zone as any Sendable)
    }
}

extension EnvironmentValues {
    /// The context `@Records` reads: the one the nearest `database` modifier put in the environment.
    @Entry var recordsContext: (any RecordsContext)? = nil
}
#endif
