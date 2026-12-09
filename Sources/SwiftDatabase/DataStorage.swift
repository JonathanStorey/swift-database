#if canImport(SwiftUI)
public import SwiftUI
#endif

/// A value stored under a key, read and written by a view, as `@AppStorage` keeps one in `UserDefaults`, kept and
/// synced as any value is.
///
/// ```swift
/// @DataStorage("preferences") private var preferences = Preferences()
///
/// Toggle("Compact rows", isOn: $preferences.isCompact)
/// ```
///
/// It is apart from every value of its type a query reads, so `@Records` never shows it, and keys are per type. Its
/// type must be registered, as every stored type is, and it may hold `@Asset` properties and one-sided `@Reference`
/// and `@References` properties, which need it to be `Identifiable`, though its `id` names nothing. Setting it, or a
/// property of it through `$preferences`, saves it at once, as `UserDefaults` does, in one transaction, so `save()`,
/// `rollback()` and `hasChanges` never touch it, and setting what it already holds saves nothing. The default is never
/// written until it is first set. Code outside a view reads it with `fetch(forKey:default:in:)` and writes it with
/// `insert(_:forKey:in:)` on a context, or `Batch.insert(_:forKey:in:)`.
///
/// Like every value, it merges by key on its type's rules: two devices changing different properties keep both, and
/// a property both changed keeps the side modified later, or the local one when either date is missing.
///
/// A view reading it refreshes when that value changes, here or anywhere it syncs, and for no other. The context is
/// the one the nearest `database` modifier put in the environment. Without one, as in a preview without the modifier,
/// it reads its default and a change goes nowhere. A read or write that fails reads the default. One that fails
/// from a mistake in the app's code, such as a type not registered, is an Xcode runtime warning in a debug build.
#if canImport(SwiftUI)
@MainActor @propertyWrapper
public struct DataStorage<Value: Codable>: DynamicProperty {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    private let key: String
    private let defaultValue: Value
    /// The zone the value is in, or `nil` for the server's `defaultZone`.
    private let zone: (any Sendable)?

    /// The value stored under the key, or the default, observing it.
    public var wrappedValue: Value {
        get {
            guard let context else { return defaultValue }
            do { return try context.fetch(forKey: key, default: defaultValue, zone: zone) } catch {
                context.log(error, "@DataStorage could not read \(Value.self) under \"\(key)\"")
                return defaultValue
            }
        }
        nonmutating set {
            do { try context?.insert(newValue, forKey: key, zone: zone) } catch {
                context?.log(error, "@DataStorage could not store \(Value.self) under \"\(key)\"")
            }
        }
    }

    /// A binding that reads the value as `wrappedValue` does and drafts each change.
    public var projectedValue: Binding<Value> {
        Binding(get: { @MainActor in wrappedValue }, set: { @MainActor (value: Value) in wrappedValue = value })
    }

    /// The value of `Value` stored under `key` in the server's `defaultZone`, or `wrappedValue` until one is set, as
    /// `@AppStorage(wrappedValue:_:)` reads one.
    public init(wrappedValue: Value, _ key: String) {
        defaultValue = wrappedValue
        self.key = key
        zone = nil
    }

    /// The value of `Value` stored under `key` in `zone`, as `init(wrappedValue:_:)` reads it in the default zone.
    ///
    /// `zone` must be the server's `Zone` type, which only the context knows, so a zone of another type reads the
    /// default and is an Xcode runtime warning.
    public init<Zone: Hashable & Codable & Sendable>(wrappedValue: Value, _ key: String, in zone: Zone) {
        defaultValue = wrappedValue
        self.key = key
        // Boxed as itself, so a zone that is itself `nil`, such as `String?.none`, stays that zone, not the default.
        self.zone = .some(zone as any Sendable)
    }
}
#endif

extension String {
    /// The type name values of the type named `name` are stored under keys as, such as `DataStorage_Preferences`,
    /// which no query of `Preferences` reads. Letters, digits and an underscore, so a server can use it as it uses
    /// the type's own name, as CloudKit takes a record type.
    init(storageOf name: String) {
        self = "DataStorage_" + name
    }

    /// Whether this names values stored under keys, as `init(storageOf:)` makes it.
    var isStorageName: Bool {
        hasPrefix("DataStorage_")
    }
}

extension Dictionary where Key == String {
    /// These entries, each also under its type's storage name, such as `DataStorage_Preferences` beside
    /// `Preferences`, so values stored under keys are read, merged and synced as their type is, leaving out the
    /// reference rows, which are never stored under a key.
    func addingStorage() -> Self {
        let referenceType: String = String(describing: Relationship.Reference.self)
        var all: Self = self
        for (name, value) in self where name != referenceType {
            all[String(storageOf: name)] = value
        }
        return all
    }
}
