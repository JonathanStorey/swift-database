#if canImport(SwiftUI)
public import Foundation
public import SwiftUI

/// The values one `@References` or `@Reference` property of a value points at, as a view shows them: fetched from the
/// context in the environment each time the body reads them, drafts included, as `@Records` fetches a query.
///
/// ```swift
/// struct NoteDetail: View {
///     @Referenced private var tags: [Tag]
///     @Referenced private var folder: Folder?
///
///     init(note: Note) {
///         _tags = Referenced(note, at: \.tags)
///         _folder = Referenced(note, at: \.folder)
///     }
///
///     var body: some View {
///         List {
///             ForEach(tags) { tag in Text(tag.name) }
///                 .onDelete { try? $tags.remove(atOffsets: $0) }
///                 .onMove { try? $tags.move(fromOffsets: $0, toOffset: $1) }
///         }
///         Text(folder?.name ?? "No folder")
///         Button("Add tag") { try? $tags.insert(Tag(name: "New")) }
///     }
/// }
/// ```
///
/// A `@References` property reads as every value it points at, in the order the references were added, and a
/// `@Reference` property as the value it points at, or `nil`. A value that was deleted is left out.
///
/// The values are read-only. `$tags` inserts and removes references through the context as drafts, as
/// `Context.insert(_:into:at:)` and `Context.remove(_:from:at:)` do, so inserting a folder replaces the old one, and a
/// new note gets its draft with its first reference. A reference's place is when it was added, so `move` adds every
/// target from the first one that moves again, in its new order.
///
/// The references are read afresh rather than from the value given, so a reference added anywhere, by this view,
/// another view or another device, shows at once. They are read from the zone the value was fetched from, or from the
/// context's `zone` for a value made in code. Like `@Records`, each read fetches, so read `tags` or `$tags` once in a
/// body, and without a `database` modifier there are no values and changes go nowhere.
@MainActor @propertyWrapper
public struct Referenced<Value>: DynamicProperty {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// The targets as a context has them now, or none without one: all of them, or the newest.
    private let read: @MainActor (_ context: (any RecordsContext)?) -> Value
    /// Adds the references to `targets`, in order, or removes them, through a context.
    private let write: @MainActor (_ context: any RecordsContext, _ targets: Value, _ isAdded: Bool) throws(DatabaseError) -> Void

    /// The values the property points at.
    public var wrappedValue: Value {
        read(context)
    }

    /// The property wrapper itself, which inserts, removes and moves references through the context.
    public var projectedValue: Self {
        self
    }

    /// The values the `@References` property at `keyPath` of `root` points at, in the order they were added.
    public init<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ root: Root, at keyPath: KeyPath<Root, References<Target>>
    ) where Value == [Target], Root.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        self.init(root, at: keyPath, reading: { $0 }, writing: { $0 })
    }

    /// The value the `@Reference` property at `keyPath` of `root` points at, or `nil`.
    public init<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ root: Root, at keyPath: KeyPath<Root, Reference<Target>?>
    ) where Value == Target?, Root.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        // The newest, as the property reads it, should two devices each have set it.
        self.init(root, at: keyPath, reading: \.last, writing: { $0.map { [$0] } ?? [] })
    }

    /// The property at `keyPath` of `root`, read as `Value` from its targets, in order, by `reading`, and written by
    /// passing each target `writing` finds in a `Value` to the context.
    private init<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ root: Root, at keyPath: PartialKeyPath<Root>, reading: @escaping ([Target]) -> Value, writing: @escaping (Value) -> [Target]
    ) where Root.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        // The zone the value was fetched from, which even a `@Reference` holding nothing keeps. A value made in code
        // has none.
        let zone: JSONRepresentation? = keyPath.referenceName.flatMap { References<Target>(of: root, at: $0) }?.zone
        read = { context in
            guard let context else { return reading([]) }
            do { return reading(try context.fetch(Target.self, at: keyPath, of: root, zone: zone)) } catch {
                context.log("@Referenced could not fetch \(Root.self).\(keyPath.referenceName ?? "?"): \(error)")
                return reading([])
            }
        }
        write = { context, targets, isAdded throws(DatabaseError) in
            for target in writing(targets) {
                if isAdded {
                    try context.insert(target, into: root, at: keyPath, zone: zone)
                } else {
                    try context.remove(target, from: root, at: keyPath, zone: zone)
                }
            }
        }
    }
}

extension Referenced {
    /// Adds a reference to `target` after the others, as `Context.insert(_:into:at:)` does, or leaves it in its place
    /// when it is already there.
    public func insert<Target>(_ target: Target) throws(DatabaseError) where Value == [Target] {
        guard let context else { return }
        try write(context, [target], true)
    }

    /// Points the property at `target`, replacing what it pointed at, as `Context.insert(_:into:at:)` does.
    public func insert<Target>(_ target: Target) throws(DatabaseError) where Value == Target? {
        guard let context else { return }
        try write(context, target, true)
    }

    /// Removes the reference to `target`, as `Context.remove(_:from:at:)` does. Both values stay.
    public func remove<Target>(_ target: Target) throws(DatabaseError) where Value == [Target] {
        guard let context else { return }
        try write(context, [target], false)
    }

    /// Removes the reference to `target`, so the property points at nothing, as `Context.remove(_:from:at:)` does.
    public func remove<Target>(_ target: Target) throws(DatabaseError) where Value == Target? {
        guard let context else { return }
        try write(context, target, false)
    }
}

extension Referenced where Value: RangeReplaceableCollection, Value.Element: Identifiable {
    /// Removes the references to the values at `offsets`, as `remove(_:)` removes each, for `onDelete`.
    public func remove(atOffsets offsets: IndexSet) throws(DatabaseError) {
        guard let context else { return }
        let values: [Value.Element] = Array(read(context))
        try write(context, Value(offsets.map { values[$0] }), false)
    }

    /// Moves the values at `source` to before the value at `destination`, as `Array`'s `move(fromOffsets:toOffset:)`
    /// does, for `onMove`.
    ///
    /// A reference's place is when it was added, so each value from the first one whose place changes is removed and
    /// added again, in its new order. The values before it keep their references.
    public func move(fromOffsets source: IndexSet, toOffset destination: Int) throws(DatabaseError) {
        guard let context else { return }
        let values: [Value.Element] = Array(read(context))
        var moved: [Value.Element] = values
        moved.move(fromOffsets: source, toOffset: destination)
        guard let start: Int = moved.indices.first(where: { moved[$0].id != values[$0].id }) else { return }
        try write(context, Value(moved[start...]), false)
        try write(context, Value(moved[start...]), true)
    }
}
#endif
