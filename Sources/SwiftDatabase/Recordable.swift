#if canImport(SwiftUI)
import Foundation
public import SwiftUI

/// One value as a view shows and changes it, found by its id in the environment's `databaseZone`, as `@Record` finds
/// it, but writable, as `@State` and `@Bindable` are. It holds only the id, so it never knows where the value came from:
/// a query, a relationship, or code.
///
/// ```swift
/// struct NoteEditor: View {
///     @Recordable var note: Note?
///     init(note: Note) { _note = Recordable(note) }
///
///     var body: some View {
///         if let title = Binding($note)?.title { TextField("Title", text: title) }
///         Button("Clear Title") { note?.title = "" }
///         Button("Delete", role: .destructive) { note = nil }
///     }
/// }
/// ```
///
/// Setting the value, or `$`, a `Binding` to it:
///
/// - **An edit of the same value** is drafted, as a row's binding drafts it.
/// - **Another value** is drafted as it is, which a saved one unchanged is not, and the property follows its id.
/// - **`nil`** deletes the value shown, by its rules, as a draft that undo and `rollback()` bring back. A `Picker` whose
///   "None" row is bound to `$note` deletes the note it shows, so bind a picker to a `@Relationship`'s
///   `$folder.binding` instead, whose `nil` only removes the reference.
///
/// A value handed to `Recordable(_:)` that the context has none of, such as a new `Note()`, is shown as it was handed
/// and inserted only once it changes, compared by its JSON, so opening an editor on a new value and leaving inserts
/// nothing. The value is kept once for the view's life, as `@State(initialValue:)` keeps its first, so a parent that
/// makes a new value on every render, with a new random id, keeps showing the first. A parent handing over a value the
/// context has, saved or drafted, is followed as always.
///
/// Every read and write is in the environment's `databaseZone`, so a value from another zone, such as a shared one, is
/// shown under `.databaseZone(_:)` naming it, or a write saves a copy in the environment's zone. Without a `database`
/// modifier there is no value and changes go nowhere, which is a runtime warning.
@MainActor @propertyWrapper
public struct Recordable<Value: Codable & Identifiable>: DynamicProperty where Value.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    @Environment(\.databaseZone) private var zone: Zone
    /// What the property read last, kept as long as the view.
    @State private var last = LastRead<Value>()
    /// The id a write moved to in place of `id`, kept as long as the view, and followed until an `init` gives another
    /// `id`.
    @State private var moved: (from: Value.ID?, to: Value.ID)? = nil
    /// The id of the value shown, or `nil` for none.
    private let id: Value.ID?
    /// The value `Recordable(_:)` was first handed, kept as long as the view, shown while the context has none with
    /// its id.
    @State private var initial: Value?

    /// The value, or `nil` when there is none, observing it. Setting it changes the value as the type describes.
    public var wrappedValue: Value? {
        get {
            let (observed, copy) = read(observingValue: true)
            return observed.values.first ?? copy
        }
        nonmutating set {
            let (observed, copy) = read(observingValue: false)
            write(newValue, over: observed.values.first, copy: copy)
        }
    }

    /// A binding to the value or `nil`, which changes it as setting the value does.
    public var projectedValue: Binding<Value?> {
        let (observed, copy) = read(observingValue: false)
        let context: (any RecordsContext)? = context
        let zone: Zone = zone
        return Binding(get: { @MainActor in
            observed.values.first.map { context?.current($0, stamp: observed.stamps[0], zone: zone) ?? $0 } ?? copy
        }, set: { @MainActor (target: Value?) in
            write(target, over: observed.values.first, copy: copy)
        })
    }

    /// The value `value` is now, found by its id, or none for `nil`.
    public init(_ value: Value?) {
        id = value?.id
        _initial = State(initialValue: value)
    }

    /// The value of `type` with `id`, or none for `nil`, as a view handed only an id, such as a navigation destination,
    /// reads it.
    public init(_ type: Value.Type, id: Value.ID?) {
        self.id = id
        _initial = State(initialValue: nil)
    }

    /// Changes `current`, the value the context has, or else `copy`, the initial value shown in its place, to `target`:
    /// drafts it, following a new id, or deletes `current` for `nil`. Setting `copy` back unchanged writes nothing.
    private func write(_ target: Value?, over current: Value?, copy: Value?) {
        guard let context else {
            return Database<Local>.warn("@Recordable has no context, so \(Value.self) did not change. Give the view a database modifier.")
        }
        if let target, let copy, target.id == copy.id {
            // Compared by JSON, which any `Codable` value has, sorted so the order of a dictionary's keys never counts.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            if let before: Data = try? encoder.encode(copy), let after: Data = try? encoder.encode(target), before == after { return }
        }
        let current: Value? = current ?? copy
        do throws(DatabaseError) {
            if let target {
                try context.insert(target, zone: zone)
                if target.id != current?.id { moved = (id, target.id) }
            } else if let current {
                // A copy the context never had leaves nothing to delete, and the property shows none from now on.
                try context.delete(Value.self, id: current.id, zone: zone)
                if current.id == copy?.id { initial = nil }
            }
        } catch {
            context.log(error, "@Recordable could not change \(Value.self)")
        }
    }

    /// The value as `LastRead` keeps it, and `initial` when it stands in for a value the context does not have yet, or
    /// none without a context.
    private func read(observingValue: Bool) -> (observed: Observed<Value>, copy: Value?) {
        guard let context else { return (Observed(), nil) }
        do throws(DatabaseError) {
            // The id a write moved to, while `init` still gives the id it moved from.
            guard var followed: Value.ID = moved.flatMap({ $0.from == id ? $0.to : nil }) ?? id else { return (Observed(), nil) }
            // A parent handing over another value the context has none of, such as a new one made on each render,
            // keeps the first.
            if let initial, initial.id != followed, try context.fetch(Value.self, id: followed, zone: zone) == nil {
                followed = initial.id
            }
            let key: AnyHashable = [AnyHashable(followed), AnyHashable(zone)]
            let observed: Observed<Value> = try last.read(from: context, for: key, zone: zone, observingValues: observingValue) { (context) throws(DatabaseError) in
                try context.observe(Value.self, id: followed, zone: zone)
            }
            return (observed, observed.values.isEmpty && initial?.id == followed ? initial : nil)
        } catch {
            context.log(error, "@Recordable could not fetch \(Value.self)")
            return (Observed(), nil)
        }
    }
}
#endif
