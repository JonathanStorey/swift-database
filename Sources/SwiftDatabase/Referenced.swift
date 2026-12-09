public import Foundation
#if canImport(SwiftUI)
public import SwiftUI
#endif

extension References {
    /// The values a `@Referenced` list points at, its `$`, as ``Records/Collection`` is for `@Records`: read-only, in
    /// the order their references were added, and able to change those references through the context they came from.
    /// Where `References<Tag>` holds the tags' ids, its `Collection` holds the tags themselves.
    ///
    /// ```swift
    /// @Referenced private var tags: [Tag]
    ///
    /// List {
    ///     ForEach($tags) { tag in Text(tag.name) }
    ///         .onDelete { try? $tags.remove(atOffsets: $0) }
    /// }
    /// Button("Add tag") { $tags.append(Tag(name: "New")) }
    /// ```
    ///
    /// Its values are what the context had when the view's body read them, drafts included, leaving out any deleted one.
    /// Each change edits a copy of the list and gives the context the difference, which it makes as drafts, as
    /// `Context.insert(_:into:at:)` and `Context.remove(_:from:at:)` make them, and the next read shows. A value appears
    /// once, since a value holds one reference to each target, and keeps its place: a reference's place is when it was
    /// added, and that one timestamp orders both sides of a many-to-many relationship, so there is no `move`.
    public struct Collection: RandomAccessCollection {
        /// The values as the body read them, in the order their references were added, with what each depends on.
        let observed: Observed<Target>
        /// The context the values came from and each change goes to, or `nil` when no `database` modifier put one in the
        /// environment, as in a preview without one.
        let context: (any RecordsContext)?
        /// The references `observed` was read from, which each change goes to.
        let references: References<Target>
        /// The zone of the value the references belong to, as the context takes it, where each value is read and edited.
        let zone: (any Sendable)?
        /// A value as the context has it now, given what it depended on when read, or `nil` when it did not change.
        private let current: @MainActor (Target, Stamp) -> Target?

        /// The values `observed` holds, read from `references` in `zone` through `context`.
        init(_ observed: Observed<Target>, context: (any RecordsContext)?, references: References<Target>, zone: (any Sendable)?)
        where Target: Codable, Target.ID: Codable & Sendable {
            self.observed = observed
            self.context = context
            self.references = references
            self.zone = zone
            current = { context?.current($0, stamp: $1, zone: zone) }
        }

        public var startIndex: Int { observed.values.startIndex }

        public var endIndex: Int { observed.values.endIndex }

        /// The value at `position` as the context has it now, read again when it changed since the body read the list,
        /// and observed for whoever reads it, such as a row.
        public subscript(position: Int) -> Target {
            // Views read it on the main actor, which a collection's requirements cannot say.
            nonisolated(unsafe) var value: Target = observed.values[position]
            let current: @MainActor (Target, Stamp) -> Target? = current
            nonisolated(unsafe) let stamp: Stamp = observed.stamps[position]
            MainActor.assumeIsolated {
                if let fresh: Target = current(value, stamp) { value = fresh }
            }
            return value
        }
    }
}

// Codable values only, which the context reads and writes. `ReferencedValue` can only promise `Identifiable`.
extension References.Collection where Target: Codable, Target.ID: Codable & Sendable {
    /// Adds a reference to `value` after the others, as `Context.insert(_:into:at:)` does, and returns `true`, or
    /// returns `false` when it adds nothing: when `value` is already here, where it stays, since a value holds one
    /// reference to each target, as `Set.insert(_:)` reports a member it already has, or when the context refuses it,
    /// which it logs, as relating a value to itself through one property. A value the context has none of is
    /// inserted with it.
    ///
    /// ```swift
    /// if !$tags.append(tag) { showAlreadyTagged = true }
    /// ```
    @MainActor @discardableResult
    public func append(_ value: Target) -> Bool {
        guard let context, !observed.values.contains(where: { $0.id == value.id }) else { return false }
        do { try change(to: observed.values + [value]) } catch {
            context.log(error, "@Referenced could not append \(Target.self) \(value.id) to \(references.source?.name ?? "?")")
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
        try context?.apply(edited.difference(from: observed.values) { $0.id == $1.id }, to: references)
    }
}

extension RecordsContext {
    /// `value` as this context has it now, read again in `zone` when anything `stamp` names changed since, observing it
    /// for the view reading it, or `nil` when it did not change or is gone.
    func current<Value: Codable & Identifiable>(_ value: Value, stamp: Stamp, zone: (any Sendable)?) -> Value? where Value.ID: Codable & Sendable {
        guard !isCurrent(stamp, observing: true) else { return nil }
        return (try? fetch(Value.self, id: value.id, zone: zone))??.value
    }
}

#if canImport(SwiftUI)
/// The values one `@References` or `@Reference` property of a value points at, as a view shows them, drafts
/// included, as `@Records` shows a query.
///
/// ```swift
/// struct NoteDetail: View {
///     @Referenced private var tags: [Tag]
///     @Referenced private var folder: Folder?
///
///     init(note: Note) {
///         _tags = Referenced(note.tags)
///         _folder = Referenced(note.folder)
///     }
///
///     var body: some View {
///         List {
///             ForEach($tags) { $tag in TextField("Name", text: $tag.name) }
///                 .onDelete { try? $tags.remove(atOffsets: $0) }
///         }
///         Picker("Folder", selection: $folder) { … }
///     }
/// }
///
/// struct TagRow: View {
///     @Referenced private var tag: Tag?
///     init(tag: Reference<Tag>) { _tag = Referenced(tag) }   // one element of `note.tags`
/// }
/// ```
///
/// A `@References` property reads as an array of every value it points at, in the order the references were added,
/// and `$tags` is a ``References/Collection`` that appends and removes them, and whose `ForEach($tags) { $tag in … }`
/// edits each tag itself as a draft. A ``Reference`` reads as the value it points at, or `nil`: a `@Reference`
/// property's newest, or an element of a `@References` list its own, while the list holds it. Its `$` is a `Binding`
/// whose value is the target itself: setting it with an edit of the same value drafts that edit, setting another value
/// points the reference at it, and setting `nil` removes the reference. Either way a change of references is made as
/// `Context.insert(_:into:at:)` and `Context.remove(_:from:at:)` make it, so a new note, or one deleted elsewhere, gets
/// its draft with its first new reference.
///
/// Either needs only the property, or the element, which carries the value it belongs to, so a view can be handed
/// `note.tags`, `note.folder` or one tag alone. The references are read afresh rather than from the list given, so a
/// reference added anywhere, by this view, another view or another device, shows at once. They are read from the zone
/// the value was fetched from, or for a value made in code, the zone the context inserted it in, else the server's
/// `defaultZone`.
///
/// The view keeps what it read and refreshes only when that changes: when the property gains or loses a reference,
/// or when a target it shows changes, which reads that target again rather than the list. `$tags` leaves each target
/// to its row, as `@Records`' `$` does. Without a `database` modifier there are no values and changes go nowhere.
@MainActor @propertyWrapper
public struct Referenced<Value: ReferencedValue>: DynamicProperty
where Value.Element: Codable & Identifiable, Value.Element.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// What the property read last, kept as long as the view.
    @State private var last = LastRead<Value.Element>()
    /// The references of the property this reads and changes, which carry the value they belong to.
    private let references: References<Value.Element>
    /// What this reads, which a new one reads afresh: the references, and the target's id for one.
    private let key: AnyHashable
    /// Reads the targets from a context.
    private let fetch: @MainActor (any RecordsContext) throws(DatabaseError) -> Observed<Value.Element>
    /// The targets as `Value`: all of them, or the one.
    private let read: ([Value.Element]) -> Value
    /// `$` for the targets read in `zone`, changing `references` through a context: a list or a `Binding`.
    private let project: @MainActor (Observed<Value.Element>, _ context: (any RecordsContext)?, _ references: References<Value.Element>, _ zone: (any Sendable)?) -> Value.Projection

    /// The values the property points at, observing each.
    public var wrappedValue: Value {
        read(targets(observingValues: true).observed.values)
    }

    /// The values the property points at, changed through the context: a ``References/Collection`` for a list, or a
    /// `Binding` for one, observing which values they are and leaving each value to whoever reads it.
    public var projectedValue: Value.Projection {
        let (observed, zone) = targets(observingValues: false)
        return project(observed, context, references, zone)
    }

    /// The values a `@References` property points at, in the order they were added, read and changed through
    /// `references`, as the property gives them, such as `note.tags`.
    public init<Target>(_ references: References<Target>) where Value == [Target] {
        self.references = references
        key = references
        fetch = { (context) throws(DatabaseError) in try context.fetch(references) }
        read = { $0 }
        project = { References.Collection($0, context: $1, references: $2, zone: $3) }
    }

    /// The value a ``Reference`` points at, or `nil`, read and changed through it, as a `@Reference` property gives it,
    /// such as `note.folder`, or as an element of a `@References` list.
    public init<Target>(_ reference: Reference<Target>) where Value == Target? {
        references = reference.references
        key = [AnyHashable(reference.references), AnyHashable(reference.id)]
        fetch = { (context) throws(DatabaseError) in try context.fetch(reference) }
        read = \.first
        project = { observed, context, references, zone in
            Binding(get: { @MainActor in
                observed.values.first.map { context?.current($0, stamp: observed.stamps[0], zone: zone) ?? $0 }
            }, set: { @MainActor (target: Target?) in
                let current: Target? = observed.values.first
                do throws(DatabaseError) {
                    if let target, target.id == current?.id {
                        try context?.insert(target, zone: zone)
                    } else {
                        try context?.apply(target.difference(from: current) { $0.id == $1.id }, to: references)
                    }
                } catch {
                    context?.log(error, "@Referenced could not set \(references.source?.name ?? "?")")
                }
            })
        }
    }

    /// The targets as `LastRead` keeps them, and the zone they are in, or none without a context.
    private func targets(observingValues: Bool) -> (observed: Observed<Value.Element>, zone: (any Sendable)?) {
        guard let context else { return (Observed(), nil) }
        do {
            let zone: any Sendable = try context.zone(of: references)
            return (try last.read(from: context, for: key, zone: zone, observingValues: observingValues, fetch: fetch), zone)
        } catch {
            context.log(error, "@Referenced could not fetch \(references.source?.name ?? "?")")
            return (Observed(), nil)
        }
    }
}

/// A value a `@Referenced` property reads, changed one element at a time, which names what its `$` gives: an array of
/// a `@References` property's targets gives a ``References/Collection``, and the optional target of a `@Reference`
/// property a `Binding`.
public protocol ReferencedValue: DiffableByElement {
    /// What a `@Referenced` property reading this value gives as `$`.
    associatedtype Projection
}

// Identifiable alone, since a conformance cannot depend on `Sendable`. Only `Referenced`'s initializers make one.
extension Array: ReferencedValue where Element: Identifiable, Element.ID: Decodable {
    public typealias Projection = References<Element>.Collection
}

extension Optional: ReferencedValue where Wrapped: Identifiable {
    public typealias Projection = Binding<Wrapped?>
}

extension References.Collection where Target: Codable, Target.ID: Codable & Sendable {
    /// A binding to the value at `position`, which reads it as the subscript does and drafts each edit of the value
    /// itself, in the zone of the value the references belong to.
    @MainActor func binding(at position: Int) -> Binding<Target> {
        Binding(get: { @MainActor in self[position] }, set: { @MainActor (value: Target) in
            do throws(DatabaseError) { try context?.insert(value, zone: zone) } catch {
                context?.log(error, "@Referenced could not edit \(Target.self) \(value.id)")
            }
        })
    }
}

extension ForEach where Content: View {
    /// A view for each value `references` point at, given a binding that edits the value itself as a draft, as
    /// SwiftUI's own `ForEach` does for a `Binding` to a collection.
    ///
    /// ```swift
    /// ForEach($tags) { $tag in TextField("Name", text: $tag.name) }
    /// ```
    ///
    /// Each row reads its value through its binding, so an edit refreshes that row alone, not the list.
    @MainActor public init<Target>(_ references: References<Target>.Collection, @ViewBuilder content: @escaping (Binding<Target>) -> Content)
    where Target: Codable, Target.ID: Codable & Sendable, Data == [Target.ID], ID == Target.ID {
        // Identified by id alone, so laying out the rows reads no value.
        let ids: [Target.ID] = references.observed.values.map(\.id)
        let positions: [Target.ID: Int] = Dictionary(zip(ids, ids.indices)) { first, _ in first }
        self.init(ids, id: \.self) { id in content(references.binding(at: positions[id] ?? 0)) }
    }
}
#endif
