#if canImport(SwiftUI)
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

    /// The value, or `nil` when there is none, observing it. Setting it changes the value as the type describes.
    public var wrappedValue: Value? {
        get { read(observingValue: true).values.first }
        nonmutating set { write(newValue, over: read(observingValue: false).values.first) }
    }

    /// A binding to the value or `nil`, which changes it as setting the value does.
    public var projectedValue: Binding<Value?> {
        let observed: Observed<Value> = read(observingValue: false)
        let context: (any RecordsContext)? = context
        let zone: Zone = zone
        return Binding(get: { @MainActor in
            observed.values.first.map { context?.current($0, stamp: observed.stamps[0], zone: zone) ?? $0 }
        }, set: { @MainActor (target: Value?) in
            write(target, over: observed.values.first)
        })
    }

    /// The value `value` is now, found by its id, or none for `nil`.
    public init(_ value: Value?) {
        id = value?.id
    }

    /// The value of `type` with `id`, or none for `nil`, as a view handed only an id, such as a navigation destination,
    /// reads it.
    public init(_ type: Value.Type, id: Value.ID?) {
        self.id = id
    }

    /// Changes `current`, the value shown, to `target`: drafts it, following a new id, or deletes `current` for `nil`.
    private func write(_ target: Value?, over current: Value?) {
        guard let context else {
            return Database<Local>.warn("@Recordable has no context, so \(Value.self) did not change. Give the view a database modifier.")
        }
        do throws(DatabaseError) {
            if let target {
                try context.insert(target, zone: zone)
                if target.id != current?.id { moved = (id, target.id) }
            } else if let current {
                try context.delete(Value.self, id: current.id, zone: zone)
            }
        } catch {
            context.log(error, "@Recordable could not change \(Value.self)")
        }
    }

    /// The value as `LastRead` keeps it, or none without a context.
    private func read(observingValue: Bool) -> Observed<Value> {
        guard let context else { return Observed() }
        // The id a write moved to, while `init` still gives the id it moved from.
        guard let followed: Value.ID = moved.flatMap({ $0.from == id ? $0.to : nil }) ?? id else { return Observed() }
        do throws(DatabaseError) {
            let key: AnyHashable = [AnyHashable(followed), AnyHashable(zone)]
            return try last.read(from: context, for: key, zone: zone, observingValues: observingValue) { (context) throws(DatabaseError) in
                try context.observe(Value.self, id: followed, zone: zone)
            }
        } catch {
            context.log(error, "@Recordable could not fetch \(Value.self)")
            return Observed()
        }
    }
}
#endif
