public import Foundation
#if canImport(SwiftUI)
public import SwiftUI
#endif

/// The value whose `@Reference` or `@References` property a `@Referenced` property reads and changes, as a context
/// finds it without knowing its type: where it is, and the value itself, so a context that has none of it, as for a
/// new note or one deleted here or elsewhere, inserts it again with the first reference added to it.
struct ReferenceSource {
    /// The value's type, property and id, such as a note's `tags`.
    let path: Relationship.Reference.Path
    /// The zone the value was fetched from, as the database stores it, or `nil` for a value made in code, which is in
    /// the context's own `zone`.
    let zone: JSONRepresentation?
    /// The value as it was given.
    let value: any Encodable

    /// The property at `keyPath` of `root`.
    init<Root: Codable & Identifiable>(_ root: Root, at keyPath: PartialKeyPath<Root>) where Root.ID: Codable & Sendable {
        let name: String? = keyPath.referenceName
        path = Relationship.Reference.Path(type: String(describing: Root.self), path: name, id: JSONRepresentation(identifier: root.id))
        // Kept in the property's storage, `_tags`, which even a `@Reference` holding nothing has.
        zone = name.flatMap { Mirror(reflecting: root).descendant("_" + $0, "references", "zone") } as? JSONRepresentation
        value = root
    }
}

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
/// Each change edits a copy of the list and gives the context the difference, which it makes as drafts, as
/// `Context.insert(_:into:at:)` and `Context.remove(_:from:at:)` make them, and the next read shows. A value appears
/// once, since a value holds one reference to each target.
public struct ReferencedRecords<Value: Identifiable>: RandomAccessCollection {
    /// The values, in the order their references were added.
    let elements: [Value]
    /// The context the values came from and each change goes to, or `nil` when no `database` modifier put one in the
    /// environment, as in a preview without one.
    private let context: (any RecordsContext)?
    /// The property whose references these are.
    private let source: ReferenceSource

    /// `elements`, which `context` changes at `source`.
    init(_ elements: [Value], context: (any RecordsContext)?, source: ReferenceSource) {
        self.elements = elements
        self.context = context
        self.source = source
    }

    public var startIndex: Int { elements.startIndex }

    public var endIndex: Int { elements.endIndex }

    public subscript(position: Int) -> Value { elements[position] }
}

// Codable values only, which the context reads and writes. `ReferencedValue` can only promise `Identifiable`.
extension ReferencedRecords where Value: Codable, Value.ID: Codable & Sendable {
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
        guard let context, !contains(where: { $0.id == value.id }) else { return false }
        do { try change(to: elements + [value]) } catch {
            context.log("@Referenced could not append \(Value.self) \(value.id) to \(source.path.name): \(error)")
            return false
        }
        return true
    }

    /// Removes the reference to `value`, as `Context.remove(_:from:at:)` does. Both values stay.
    @MainActor public func remove(_ value: Value) throws(DatabaseError) {
        try change(to: elements.filter { $0.id != value.id })
    }

    /// Removes the references to the values at `offsets`, as `remove(_:)` removes each, for `onDelete`.
    @MainActor public func remove(atOffsets offsets: IndexSet) throws(DatabaseError) {
        var edited: [Value] = elements
        edited.removeSubranges(RangeSet(offsets, within: edited))
        try change(to: edited)
    }

    /// Moves the values at `offsets` to before the value at `destination`, as `Array`'s `move(fromOffsets:toOffset:)`
    /// does, for `onMove`.
    ///
    /// A reference's place is when it was added, so each value from the first one whose place changes is removed and
    /// added again, in its new order. The values before it keep their references.
    @MainActor public func move(fromOffsets offsets: IndexSet, toOffset destination: Int) throws(DatabaseError) {
        var edited: [Value] = elements
        edited.moveSubranges(RangeSet(offsets, within: edited), to: destination)
        try change(to: edited)
    }

    /// Changes the references so that the list reads `edited`, as one difference matching values by id.
    @MainActor private func change(to edited: [Value]) throws(DatabaseError) {
        try context?.apply(edited.difference(from: elements) { $0.id == $1.id }, into: source)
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
/// the old one, and setting `nil` removes the reference. A value that was deleted is left out. Either way a change is
/// the difference between the old and new value, which the context makes as drafts, as `Context.insert(_:into:at:)`
/// and `Context.remove(_:from:at:)` make them, so a new note, or one deleted elsewhere, gets its draft with its first
/// new reference.
///
/// The references are read afresh rather than from the value given, so a reference added anywhere, by this view,
/// another view or another device, shows at once. They are read from the zone the value was fetched from, or from the
/// context's `zone` for a value made in code. Like `@Records`, each read fetches, so read `tags` or `$tags` once in a
/// body, and without a `database` modifier there are no values and changes go nowhere.
@MainActor @propertyWrapper
public struct Referenced<Value: ReferencedValue>: DynamicProperty
where Value.Element: Codable & Identifiable, Value.Element.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// The property this reads and changes.
    private let source: ReferenceSource
    /// The targets as `Value`: all of them, or the newest.
    private let read: ([Value.Element]) -> Value
    /// `$` for the targets, changing them through a context at `source`: a list or a `Binding`.
    private let project: @MainActor (_ targets: [Value.Element], _ context: (any RecordsContext)?, _ source: ReferenceSource) -> Value.Projection

    /// The values the property points at.
    public var wrappedValue: Value {
        read(targets)
    }

    /// The values the property points at, changed through the context: a ``ReferencedRecords`` for a list, or a
    /// `Binding` for one.
    public var projectedValue: Value.Projection {
        project(targets, context, source)
    }

    /// The values the `@References` property at `keyPath` of `root` points at, in the order they were added.
    public init<Root: Codable & Identifiable, Target>(_ root: Root, at keyPath: KeyPath<Root, References<Target>>)
    where Value == [Target], Root.ID: Codable & Sendable {
        source = ReferenceSource(root, at: keyPath)
        read = { $0 }
        project = { ReferencedRecords($0, context: $1, source: $2) }
    }

    /// The value the `@Reference` property at `keyPath` of `root` points at, or `nil`.
    public init<Root: Codable & Identifiable, Target>(_ root: Root, at keyPath: KeyPath<Root, Reference<Target>?>)
    where Value == Target?, Root.ID: Codable & Sendable {
        source = ReferenceSource(root, at: keyPath)
        // The newest, as the property reads it, should two devices each have set it.
        read = \.last
        project = { targets, context, source in
            Binding(get: { @MainActor in targets.last }, set: { @MainActor (target: Target?) in
                do { try context?.apply(target.difference(from: targets.last) { $0.id == $1.id }, into: source) } catch {
                    context?.log("@Referenced could not set \(source.path.name): \(error)")
                }
            })
        }
    }

    /// The targets as the context has them now, in the order they were added, or none without one.
    private var targets: [Value.Element] {
        guard let context else { return [] }
        do { return try context.fetch(Value.Element.self, at: source) } catch {
            context.log("@Referenced could not fetch \(source.path.name): \(error)")
            return []
        }
    }
}

/// A value a `@Referenced` property reads, changed one element at a time, which names what its `$` gives: an array of
/// a `@References` property's targets gives a ``ReferencedRecords``, and the optional target of a `@Reference`
/// property a `Binding`.
public protocol ReferencedValue: DiffableByElement {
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
