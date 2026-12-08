public import Foundation
#if canImport(SwiftUI)
public import SwiftUI
#endif

/// The values a `@Referenced` list points at, as `FetchedRecords` is for `@Records`: read-only, in the order their
/// references were added, and able to change those references through the context they came from.
///
/// ```swift
/// @Referenced private var tags: [Tag]
///
/// List {
///     ForEach($tags) { tag in Text(tag.name) }
///         .onDelete { try? $tags.remove(atOffsets: $0) }
///         .onMove { try? $tags.move(fromOffsets: $0, toOffset: $1) }
/// }
/// Button("Add tag") { $tags.append(Tag(name: "New")) }
/// ```
///
/// Its values are what the context had when the view's body read them, drafts included, leaving out any deleted one.
/// Each change goes to the context as a draft, as `Context.insert(_:into:at:)` and `Context.remove(_:from:at:)` make
/// it, which the next read shows. A value appears once, since a value holds one reference to each target.
public struct ReferencedRecords<Value: Identifiable>: RandomAccessCollection {
    /// The values, in the order their references were added.
    let elements: [Value]
    /// The context the values came from and each change goes to, or `nil` when no `database` modifier put one in the
    /// environment, as in a preview without one.
    private let context: (any RecordsContext)?
    /// Adds the reference to a value, or removes it, through a context, and says whether it added one that was not
    /// there already.
    private let change: @MainActor (_ context: any RecordsContext, _ value: Value, _ isAdded: Bool) throws(DatabaseError) -> Bool

    /// `elements`, which `change` adds to or removes from through `context`.
    init(
        _ elements: [Value], context: (any RecordsContext)?,
        change: @escaping @MainActor (_ context: any RecordsContext, _ value: Value, _ isAdded: Bool) throws(DatabaseError) -> Bool
    ) {
        self.elements = elements
        self.context = context
        self.change = change
    }

    public var startIndex: Int { elements.startIndex }

    public var endIndex: Int { elements.endIndex }

    public subscript(position: Int) -> Value { elements[position] }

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
    public func append(_ value: Value) -> Bool {
        guard let context else { return false }
        do { return try change(context, value, true) } catch {
            context.log("@Referenced could not append \(Value.self) \(value.id): \(error)")
            return false
        }
    }

    /// Removes the reference to `value`, as `Context.remove(_:from:at:)` does. Both values stay.
    @MainActor public func remove(_ value: Value) throws(DatabaseError) {
        guard let context else { return }
        _ = try change(context, value, false)
    }

    /// Removes the references to the values at `offsets`, as `remove(_:)` removes each, for `onDelete`.
    @MainActor public func remove(atOffsets offsets: IndexSet) throws(DatabaseError) {
        for value in offsets.map({ elements[$0] }) {
            try remove(value)
        }
    }

    /// Moves the values at `source` to before the value at `destination`, as `Array`'s `move(fromOffsets:toOffset:)`
    /// does, for `onMove`.
    ///
    /// A reference's place is when it was added, so each value from the first one whose place changes is removed and
    /// added again, in its new order. The values before it keep their references.
    @MainActor public func move(fromOffsets source: IndexSet, toOffset destination: Int) throws(DatabaseError) {
        guard let context else { return }
        // The values that stay, with the moved ones, in order, put where `destination` was among them.
        var moved: [Value] = elements.indices.filter { !source.contains($0) }.map { elements[$0] }
        moved.insert(contentsOf: source.map { elements[$0] }, at: destination - source.count(in: 0..<destination))
        guard let start: Int = moved.indices.first(where: { moved[$0].id != elements[$0].id }) else { return }
        for value in moved[start...] { _ = try change(context, value, false) }
        for value in moved[start...] { _ = try change(context, value, true) }
    }
}

#if canImport(SwiftUI)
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
///             ForEach($tags) { tag in Text(tag.name) }
///                 .onDelete { try? $tags.remove(atOffsets: $0) }
///                 .onMove { try? $tags.move(fromOffsets: $0, toOffset: $1) }
///         }
///         Picker("Folder", selection: $folder) { … }
///     }
/// }
/// ```
///
/// A `@References` property reads as an array of every value it points at, in the order the references were added,
/// and `$tags` is a ``ReferencedRecords`` that appends, removes and moves them. A `@Reference` property reads as the
/// value it points at, or `nil`, and `$folder` is a `Binding`: setting a value points the property at it, replacing
/// the old one, and setting `nil` removes the reference. A value that was deleted is left out. Every change is a draft
/// in the context, as `Context.insert(_:into:at:)` and `Context.remove(_:from:at:)` make it, so a new note gets its
/// draft with its first reference.
///
/// The references are read afresh rather than from the value given, so a reference added anywhere, by this view,
/// another view or another device, shows at once. They are read from the zone the value was fetched from, or from the
/// context's `zone` for a value made in code. Like `@Records`, each read fetches, so read `tags` or `$tags` once in a
/// body, and without a `database` modifier there are no values and changes go nowhere.
@MainActor @propertyWrapper
public struct Referenced<Value: ReferencedValue>: DynamicProperty {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// The targets as a context has them now, or none without one: all of them, or the newest.
    private let read: @MainActor (_ context: (any RecordsContext)?) -> Value
    /// The targets as a context has them now, with what it takes to change them through it.
    private let project: @MainActor (_ context: (any RecordsContext)?) -> Value.Projection

    /// The values the property points at.
    public var wrappedValue: Value {
        read(context)
    }

    /// The values the property points at, changed through the context: a ``ReferencedRecords`` for a list, or a
    /// `Binding` for one.
    public var projectedValue: Value.Projection {
        project(context)
    }

    /// The values the `@References` property at `keyPath` of `root` points at, in the order they were added.
    public init<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ root: Root, at keyPath: KeyPath<Root, References<Target>>
    ) where Value == [Target], Root.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        self.init(root, at: keyPath, reading: { $0 }) { targets, context, change in
            ReferencedRecords(targets, context: context, change: change)
        }
    }

    /// The value the `@Reference` property at `keyPath` of `root` points at, or `nil`.
    public init<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ root: Root, at keyPath: KeyPath<Root, Reference<Target>?>
    ) where Value == Target?, Root.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        // The newest, as the property reads it, should two devices each have set it.
        self.init(root, at: keyPath, reading: \.last) { (targets: [Target], context, change) in
            Binding(get: { @MainActor in targets.last }, set: { @MainActor (target: Target?) in
                guard let context else { return }
                do {
                    // Inserting replaces what it pointed at, so only `nil` removes.
                    if let target { _ = try change(context, target, true) } else if let old = targets.last { _ = try change(context, old, false) }
                } catch {
                    context.log("@Referenced could not set \(Root.self).\(keyPath.referenceName ?? "?"): \(error)")
                }
            })
        }
    }

    /// The property at `keyPath` of `root`, read as `Value` from its targets, in order, by `reading`, and given to
    /// `$` as `projecting` makes it from the same targets, a context and what changes one target's reference there.
    private init<Root: Codable & Identifiable, Target: Codable & Identifiable>(
        _ root: Root, at keyPath: PartialKeyPath<Root>, reading: @escaping ([Target]) -> Value,
        projecting: @escaping @MainActor (
            _ targets: [Target], _ context: (any RecordsContext)?,
            _ change: @escaping @MainActor (_ context: any RecordsContext, _ target: Target, _ isAdded: Bool) throws(DatabaseError) -> Bool
        ) -> Value.Projection
    ) where Root.ID: Codable & Sendable, Target.ID: Codable & Sendable {
        // The zone the value was fetched from, which even a `@Reference` holding nothing keeps. A value made in code
        // has none.
        let zone: JSONRepresentation? = keyPath.referenceName.flatMap { References<Target>(of: root, at: $0) }?.zone
        let fetch: @MainActor ((any RecordsContext)?) -> [Target] = { context in
            guard let context else { return [] }
            do { return try context.fetch(Target.self, at: keyPath, of: root, zone: zone) } catch {
                context.log("@Referenced could not fetch \(Root.self).\(keyPath.referenceName ?? "?"): \(error)")
                return []
            }
        }
        read = { context in reading(fetch(context)) }
        project = { context in
            projecting(fetch(context), context) { context, target, isAdded throws(DatabaseError) in
                guard isAdded else {
                    try context.remove(target, from: root, at: keyPath, zone: zone)
                    return false
                }
                return try context.insert(target, into: root, at: keyPath, zone: zone)
            }
        }
    }
}

/// A value a `@Referenced` property reads, which names what its `$` gives: an array of a `@References` property's
/// targets gives a ``ReferencedRecords``, and the optional target of a `@Reference` property a `Binding`.
public protocol ReferencedValue {
    /// What a `@Referenced` property reading this value gives as `$`.
    associatedtype Projection
}

// Identifiable alone, since a conformance cannot depend on `Sendable`. Only `Referenced`'s initializers make one.
extension Array: ReferencedValue where Element: Identifiable {
    public typealias Projection = ReferencedRecords<Element>
}

extension Optional: ReferencedValue where Wrapped: Identifiable {
    public typealias Projection = Binding<Wrapped?>
}
#endif
