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
/// Each change edits a copy of the list and gives the context the difference, which it makes as drafts, as
/// `Context.insert(_:into:at:)` and `Context.remove(_:from:at:)` make them, and the next read shows. A value appears
/// once, since a value holds one reference to each target.
public struct ReferencedRecords<Value: Identifiable>: RandomAccessCollection where Value.ID: Decodable {
    /// The values, in the order their references were added.
    let elements: [Value]
    /// The context the values came from and each change goes to, or `nil` when no `database` modifier put one in the
    /// environment, as in a preview without one.
    private let context: (any RecordsContext)?
    /// The references `elements` were read from, which each change goes to.
    private let references: References<Value>

    /// `elements`, read from `references` through `context`.
    init(_ elements: [Value], context: (any RecordsContext)?, references: References<Value>) {
        self.elements = elements
        self.context = context
        self.references = references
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
            context.log("@Referenced could not append \(Value.self) \(value.id) to \(references.source?.name ?? "?"): \(error)")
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
        try context?.apply(edited.difference(from: elements) { $0.id == $1.id }, to: references)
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
///         _tags = Referenced(note.tags)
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
/// A list needs only the property's ``References``, which carry the value they belong to, so a view can be handed
/// `note.tags` alone. The references are read afresh rather than from the list given, so a reference added anywhere,
/// by this view, another view or another device, shows at once. They are read from the zone the value was fetched from, or from the
/// context's `zone` for a value made in code. Like `@Records`, each read fetches, so read `tags` or `$tags` once in a
/// body, and without a `database` modifier there are no values and changes go nowhere.
@MainActor @propertyWrapper
public struct Referenced<Value: ReferencedValue>: DynamicProperty
where Value.Element: Codable & Identifiable, Value.Element.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// The references of the property this reads and changes, which carry the value they belong to.
    private let references: References<Value.Element>
    /// The targets as `Value`: all of them, or the newest.
    private let read: ([Value.Element]) -> Value
    /// `$` for the targets, changing `references` through a context: a list or a `Binding`.
    private let project: @MainActor (_ targets: [Value.Element], _ context: (any RecordsContext)?, _ references: References<Value.Element>) -> Value.Projection

    /// The values the property points at.
    public var wrappedValue: Value {
        read(targets)
    }

    /// The values the property points at, changed through the context: a ``ReferencedRecords`` for a list, or a
    /// `Binding` for one.
    public var projectedValue: Value.Projection {
        project(targets, context, references)
    }

    /// The values a `@References` property points at, in the order they were added, read and changed through
    /// `references`, as the property gives them, such as `note.tags`.
    public init<Target>(_ references: References<Target>) where Value == [Target] {
        self.references = references
        read = { $0 }
        project = { ReferencedRecords($0, context: $1, references: $2) }
    }

    /// The value the `@Reference` property at `keyPath` of `root` points at, or `nil`.
    public init<Root: Codable & Identifiable & Sendable, Target>(_ root: Root, at keyPath: KeyPath<Root, Reference<Target>?>)
    where Value == Target?, Root.ID: Codable & Sendable {
        references = References(root, at: keyPath)
        // The newest, as the property reads it, should two devices each have set it.
        read = \.last
        project = { targets, context, references in
            Binding(get: { @MainActor in targets.last }, set: { @MainActor (target: Target?) in
                do { try context?.apply(target.difference(from: targets.last) { $0.id == $1.id }, to: references) } catch {
                    context?.log("@Referenced could not set \(references.source?.name ?? "?"): \(error)")
                }
            })
        }
    }

    /// The targets as the context has them now, in the order they were added, or none without one.
    private var targets: [Value.Element] {
        guard let context else { return [] }
        do { return try context.fetch(references) } catch {
            context.log("@Referenced could not fetch \(references.source?.name ?? "?"): \(error)")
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
extension Array: ReferencedValue where Element: Identifiable, Element.ID: Decodable {
    public typealias Projection = ReferencedRecords<Element>
}

extension Optional: ReferencedValue where Wrapped: Identifiable {
    public typealias Projection = Binding<Wrapped?>
}
#endif
