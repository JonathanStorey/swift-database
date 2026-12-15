#if canImport(SwiftUI)
import Foundation
public import SwiftUI

/// One value as a view shows and changes it: the newest the context has with the handed value's id, drafts included,
/// writable as `@State` and `@Bindable` are.
///
/// ```swift
/// struct NoteDetail: View {
///     @Record var note: Note   // memberwise: NoteDetail(note: note)
///
///     var body: some View {
///         TextField("Title", text: $note.title)
///         Button("Clear Title") { note.title = "" }
///     }
/// }
/// ```
///
/// The value handed over says only which value to show. Each time the view updates, the property reads the value with
/// that id from the context, so a parent handing over a copy it read a while ago, such as a navigation route, shows the
/// value as it is now. The handed value is shown only while the context has none with its id: a new value not inserted
/// yet, or one deleted elsewhere. The id follows the parent, so a parent handing over another value the context has
/// shows that one. A parent handing over a value the context has none of, with another id than the first it handed,
/// keeps showing the first, as `@State(initialValue:)` does, so `@Record var note = Note()` stays on one new note
/// though the parent makes a new `Note()` on every update. To start over on a new value, give the view a new
/// identity, as `.id(note.id)` does.
///
/// Reading never inserts. Setting the value, or `$`, a `Binding` to it, drafts the change, as a row's binding drafts
/// it, which inserts a new value, or a deleted one again, the first time it changes. Setting the value as it is shown,
/// compared by its JSON, writes nothing, so opening an editor on a new value and leaving inserts nothing. A value with
/// another id is refused with a runtime warning, as `ForEach`'s bindings refuse it: hand the view the other value
/// instead. A record never deletes: delete with the context, as `Context.delete(_:in:)` does.
///
/// The value is in the zone `in:` names, else the one the nearest `databaseZone(_:)` set, else `Zone.default`. Without a
/// `database` modifier the handed value is shown and changes go nowhere, which is a runtime warning.
@MainActor @propertyWrapper
public struct Record<Value: Codable & Identifiable>: DynamicProperty where Value.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    @Environment(\.databaseZone) private var environmentZone: Zone
    /// What the property read last, kept as long as the view.
    @State private var last = LastRead<Value>()
    /// The value the parent handed over last: its id names the value shown, and it is shown while the context has none.
    private let handed: Value
    /// The value first handed over, kept as long as the view, as `@State(initialValue:)` keeps its first: shown in place
    /// of a later handed value the context has none of, such as a new `Note()` a parent makes on every update.
    @State private var first: Value
    /// The zone `in:` named, or `nil` for the environment's `databaseZone`.
    private let zone: Zone?

    /// The value, observing it. Setting it drafts the change, as the type describes.
    public var wrappedValue: Value {
        get { read(observingValue: true) }
        nonmutating set { write(newValue) }
    }

    /// A binding to the value, which drafts each change as setting the value does.
    public var projectedValue: Binding<Value> {
        Binding(get: { @MainActor in read(observingValue: false) }, set: { @MainActor (target: Value) in write(target) })
    }

    /// The value with `wrappedValue`'s id in the environment's `databaseZone`, or `wrappedValue` while there is none.
    public init(wrappedValue: Value) {
        handed = wrappedValue
        _first = State(initialValue: wrappedValue)
        zone = nil
    }

    /// The value with `wrappedValue`'s id in `zone`, whatever the environment's `databaseZone`, or `wrappedValue` while
    /// there is none.
    public init(wrappedValue: Value, in zone: Zone) {
        handed = wrappedValue
        _first = State(initialValue: wrappedValue)
        self.zone = zone
    }

    /// The value the context has with `handed`'s id, as `LastRead` keeps it, or else `handed`, or `first` in place of a
    /// handed value with another id the context has none of.
    private func read(observingValue: Bool) -> Value {
        guard let context else { return handed }
        let zone: Zone = zone ?? environmentZone
        do throws(DatabaseError) {
            // A parent handing over another value the context has none of, such as a new one made on each update,
            // keeps the first.
            var fallback: Value = handed
            if handed.id != first.id, try context.fetch(Value.self, id: handed.id, zone: zone) == nil { fallback = first }
            let id: Value.ID = fallback.id
            let key: AnyHashable = [AnyHashable(id), AnyHashable(zone)]
            let observed: Observed<Value> = try last.read(from: context, for: key, zone: zone, observingValues: observingValue) { (context) throws(DatabaseError) in
                try context.observe(Value.self, id: id, zone: zone)
            }
            return observed.values.first ?? fallback
        } catch {
            context.log(error, "@Record could not fetch \(Value.self)")
            return handed
        }
    }

    /// Drafts `target` in place of the value shown, unless it is the value shown, unchanged, or has another id.
    private func write(_ target: Value) {
        guard let context else {
            return Database<Local>.warn("@Record has no context, so \(Value.self) did not change. Give the view a database modifier.")
        }
        let shown: Value = read(observingValue: false)
        guard target.id == shown.id else {
            return Database<Local>.warn("@Record shows \(Value.self) \(shown.id), so it was not set to \(target.id). Hand the view that value instead.")
        }
        // Compared by JSON, which any `Codable` value has, sorted so the order of a dictionary's keys never counts.
        let encoder: JSONEncoder = .canonical
        if let before: Data = try? encoder.encode(shown), let after: Data = try? encoder.encode(target), before == after { return }
        do throws(DatabaseError) {
            try context.insert(target, zone: zone ?? environmentZone)
        } catch {
            context.log(error, "@Record could not change \(Value.self)")
        }
    }
}
#endif
