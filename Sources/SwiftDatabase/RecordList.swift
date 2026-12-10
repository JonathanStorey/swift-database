public import Foundation
#if canImport(SwiftUI)
public import SwiftUI
#endif

extension Observed {
    /// The values in `sortBy` order, each keeping what it depends on, and in their own order where `sortBy` ties, as a
    /// `@RecordList` of references sorts what the context read in the order the references were added.
    func sorted(by sortBy: [SortDescriptor<Value>]) -> Observed {
        guard !sortBy.isEmpty else { return self }
        let order: [Int] = values.indices.sorted { left, right in
            for descriptor in sortBy {
                switch descriptor.compare(values[left], values[right]) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return left < right
        }
        return Observed(values: order.map { values[$0] }, count: count, stamp: stamp, stamps: order.map { stamps[$0] })
    }
}

#if canImport(SwiftUI)
/// The values a view shows as a list, drafts included: a query of `Target`, or the targets of one `@References`
/// property of a `Source`. The type says which, so each can do only what fits it.
///
/// ```swift
/// @RecordList(sortBy: [SortDescriptor(\.title)]) var albums: [Album]   // a query: `Source` is `Never`
/// @RecordList<Tag, Note> var tags: [Tag]                                  // a note's tags
///
/// init(note: Note) { _tags = RecordList(note.tags) }
/// ```
///
/// The values are get-only, and `$` is a ``Collection`` that changes them through the context. A query's inserts and
/// deletes values, and loads more as a long list scrolls. A list of references appends and removes references, and both
/// values stay. `ForEach($albums) { $album in … }` edits each value itself as a draft, whichever it is.
///
/// A query reads the zone `in:` names, else the one the nearest `databaseZone(_:)` set, else `Zone.default`. References
/// are read from the zone of the value they belong to. Without a `database` modifier there are no values and changes go
/// nowhere.
@MainActor @propertyWrapper
public struct RecordList<Target: Codable & Identifiable, Source>: DynamicProperty where Target.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    @Environment(\.databaseZone) private var environmentZone: Zone
    /// How many batches a query loaded, kept as long as the view.
    @State private var batches: Int = 1
    /// What the property read last, kept as long as the view.
    @State private var last = LastRead<Target>()
    /// New with each `init`, as a query's predicate may be, which reads afresh. A body run alone keeps it.
    private let made: UUID = UUID()
    private let predicate: Predicate<Target>?
    private let sortBy: [SortDescriptor<Target>]
    private let batchSize: Int?
    /// The zone a query's `in:` named, or `nil` for the environment's `databaseZone`.
    private let zone: Zone?
    /// The references read in place of a query.
    private let references: References<Target>?

    /// The values, observing each.
    public var wrappedValue: [Target] {
        collection(observingValues: true).observed.values
    }

    /// The values, with what it takes to change them, observing which values they are and leaving each value to
    /// whoever reads it.
    public var projectedValue: Collection {
        collection(observingValues: false)
    }

    /// The values as `LastRead` keeps them, in the zone they are in, or none without a context.
    private func collection(observingValues: Bool) -> Collection {
        let batches: State<Int> = _batches
        let load: @MainActor (Int) -> Void = { batches.wrappedValue = $0 }
        guard let context else { return Collection(Observed(), batches: 1, context: nil, zone: nil, references: references, load: load) }
        do throws(DatabaseError) {
            if let references {
                if let holder = references.holder, !(holder is Source) {
                    throw .schema("@RecordList<\(Target.self), \(Source.self)> was given the references of a \(type(of: holder)).")
                }
                let zone: Zone = try context.zone(of: references)
                // A sorted list observes each value, whose edit may move it.
                let observed: Observed<Target> = try last.read(from: context, for: references, zone: zone, observingValues: observingValues || !sortBy.isEmpty) {
                    (context) throws(DatabaseError) in try context.fetch(references)
                }
                return Collection(observed.sorted(by: sortBy), batches: 1, context: context, zone: zone, references: references, load: load)
            }
            let zone: Zone = zone ?? environmentZone
            // A batch holds at least one value, so a size below 1 reads as 1.
            let loaded: Int = Swift.max(batches.wrappedValue, 1)
            let limit: Int? = batchSize.map { Swift.max($0, 1) * loaded }
            let key: AnyHashable = [AnyHashable(made), AnyHashable(loaded), AnyHashable(zone)]
            let observed: Observed<Target> = try last.read(from: context, for: key, zone: zone, observingValues: observingValues) {
                (context) throws(DatabaseError) in
                try context.fetch(Target.self, where: predicate, sortBy: sortBy, limit: limit, zone: zone)
            }
            return Collection(observed, batches: loaded, context: context, zone: zone, references: nil, load: load)
        } catch {
            context.log(error, "@RecordList could not fetch \(Target.self)")
            return Collection(Observed(), batches: 1, context: context, zone: nil, references: references, load: load)
        }
    }

    /// The values a list holds, read from a query or from references.
    private init(
        where predicate: Predicate<Target>?, sortBy: [SortDescriptor<Target>], batchSize: Int?, zone: Zone?, references: References<Target>?
    ) {
        self.predicate = predicate
        self.sortBy = sortBy
        self.batchSize = batchSize
        self.zone = zone
        self.references = references
    }
}

extension RecordList where Source == Never {
    /// The values of `Target` in the environment's `databaseZone` that `predicate` accepts, sorted by `sortBy`, loaded
    /// `batchSize` at a time, or all at once without a batch size, as `@Records` reads them.
    public init(where predicate: Predicate<Target>? = nil, sortBy: [SortDescriptor<Target>] = [], batchSize: Int? = nil) {
        self.init(where: predicate, sortBy: sortBy, batchSize: batchSize, zone: nil, references: nil)
    }

    /// The values of `Target` in `zone`, whatever the environment's `databaseZone`.
    public init(where predicate: Predicate<Target>? = nil, sortBy: [SortDescriptor<Target>] = [], batchSize: Int? = nil, in zone: Zone) {
        self.init(where: predicate, sortBy: sortBy, batchSize: batchSize, zone: zone, references: nil)
    }
}

extension RecordList where Source: Identifiable {
    /// The values `references` point at, such as `note.tags`, in the order they were added, or in `sortBy` order.
    /// `references` must belong to a `Source`, which the declaration names, as `@RecordList<Tag, Note>`: those of
    /// another type show no values and are an Xcode runtime warning.
    public init(_ references: References<Target>, sortBy: [SortDescriptor<Target>] = []) {
        self.init(where: nil, sortBy: sortBy, batchSize: nil, zone: nil, references: references)
    }
}

extension RecordList {
    /// The values a `@RecordList` property reads, and its `$`: read-only, in order, and able to change them through the
    /// context they came from, as fits a query or a list of references.
    ///
    /// ```swift
    /// ForEach($albums) { $album in TextField("Title", text: $album.title) }
    ///     .onDelete { try? $albums.delete(atOffsets: $0) }   // a query deletes values
    /// ForEach($tags) { tag in Text(tag.name) }
    ///     .onDelete { try? $tags.remove(atOffsets: $0) }     // references are removed, and the tags stay
    /// ```
    public struct Collection: RandomAccessCollection {
        /// The values as the body read them, with what each depends on.
        let observed: Observed<Target>
        /// How many batches a query loaded, at least 1.
        fileprivate let batches: Int
        /// The context the values came from and each change goes to, or `nil` without one.
        fileprivate let context: (any RecordsContext)?
        /// The zone the values are in, where each is edited.
        fileprivate let zone: Zone?
        /// The references the values were read from, or `nil` for a query.
        fileprivate let references: References<Target>?
        /// Asks the view to load this many batches.
        fileprivate let load: @MainActor (Int) -> Void

        fileprivate init(
            _ observed: Observed<Target>, batches: Int, context: (any RecordsContext)?, zone: Zone?, references: References<Target>?,
            load: @escaping @MainActor (Int) -> Void
        ) {
            self.observed = observed
            self.batches = batches
            self.context = context
            self.zone = zone
            self.references = references
            self.load = load
        }

        public var startIndex: Int { observed.values.startIndex }

        public var endIndex: Int { observed.values.endIndex }

        /// The value at `position` as the context has it now, read again when it changed since the body read the list,
        /// and observed for whoever reads it, such as a row.
        public subscript(position: Int) -> Target {
            // Views read it on the main actor, which a collection's requirements cannot say.
            nonisolated(unsafe) var value: Target = observed.values[position]
            guard let context else { return value }
            nonisolated(unsafe) let stamp: Stamp = observed.stamps[position]
            let zone: Zone? = zone
            MainActor.assumeIsolated {
                if let fresh: Target = context.current(value, stamp: stamp, zone: zone) { value = fresh }
            }
            return value
        }

        /// A binding to the value at `position`, which reads it as the subscript does and drafts each edit of the value
        /// itself, in its zone.
        @MainActor func binding(at position: Int) -> Binding<Target> {
            Binding(get: { @MainActor in self[position] }, set: { @MainActor (value: Target) in
                do throws(DatabaseError) { try context?.insert(value, zone: zone) } catch {
                    context?.log(error, "@RecordList could not edit \(Target.self) \(value.id)")
                }
            })
        }
    }
}

extension RecordList.Collection where Source == Never {
    /// How many values the query accepts, loaded or not, so that `count` below it means `loadMore()` shows more.
    public var totalCount: Int {
        // Never below what loaded, should another task's save land between the fetch and the count.
        Swift.max(observed.count, observed.values.count)
    }

    /// Loads one more batch, or does nothing once every value is loaded.
    @MainActor public func loadMore() {
        if count < totalCount { load(batches + 1) }
    }

    /// Drafts `value` in the query's zone, as `Context.insert(_:in:)` does. It shows wherever `sortBy` puts it, if the
    /// predicate accepts it.
    @MainActor public func insert(_ value: Target) {
        do { try context?.insert(value, zone: zone) } catch {
            context?.log(error, "@RecordList could not insert \(Target.self)")
        }
    }

    /// Deletes `value` from the query's zone, following each delete rule, as `Context.delete(_:in:)` does.
    @MainActor public func delete(_ value: Target) throws(DatabaseError) {
        try context?.delete(Target.self, id: value.id, zone: zone)
    }

    /// Deletes the values at `offsets`, as `delete(_:)` deletes each, for `onDelete`.
    @MainActor public func delete(atOffsets offsets: IndexSet) throws(DatabaseError) {
        for value in offsets.map({ observed.values[$0] }) {
            try delete(value)
        }
    }
}

extension RecordList.Collection where Source: Identifiable {
    /// Adds a reference to `value` after the others, as `Context.insert(_:into:at:)` does, and returns `true`, or
    /// returns `false` when `value` is already here or the context refuses it, which it logs. A value the context has
    /// none of is inserted with it.
    @MainActor @discardableResult
    public func append(_ value: Target) -> Bool {
        guard context != nil, !observed.values.contains(where: { $0.id == value.id }) else { return false }
        do { try change(to: observed.values + [value]) } catch {
            context?.log(error, "@RecordList could not append \(Target.self) \(value.id)")
            return false
        }
        return true
    }

    /// Removes the reference to `value`, as `Context.remove(_:from:at:)` does. Both values stay.
    @MainActor public func remove(_ value: Target) throws(DatabaseError) {
        try change(to: observed.values.filter { $0.id != value.id })
    }

    /// Removes the references to the values at `offsets`, as `remove(_:)` removes each, for `onDelete`.
    @MainActor public func remove(atOffsets offsets: IndexSet) throws(DatabaseError) {
        var edited: [Target] = observed.values
        edited.removeSubranges(RangeSet(offsets, within: edited))
        try change(to: edited)
    }

    /// Changes the references so that the list reads `edited`, as one difference matching values by id.
    @MainActor private func change(to edited: [Target]) throws(DatabaseError) {
        guard let references else { return }
        try context?.apply(edited.difference(from: observed.values) { $0.id == $1.id }, to: references)
    }
}

extension ForEach where Content: View {
    /// A view for each value `list` holds, given a binding that edits it as a draft, as SwiftUI's own `ForEach` does
    /// for a `Binding` to a collection.
    @MainActor public init<Target, Source>(_ list: RecordList<Target, Source>.Collection, @ViewBuilder content: @escaping (Binding<Target>) -> Content)
    where Data == [Target.ID], ID == Target.ID {
        // Identified by id alone, so laying out the rows reads no value.
        let ids: [Target.ID] = list.observed.values.map(\.id)
        let positions: [Target.ID: Int] = Dictionary(zip(ids, ids.indices)) { first, _ in first }
        self.init(ids, id: \.self) { id in content(list.binding(at: positions[id] ?? 0)) }
    }
}
#endif
