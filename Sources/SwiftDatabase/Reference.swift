import Synchronization
import Versioning
#if canImport(SwiftUI)
public import SwiftUI
#endif

/// Makes `var folder: Folder?` a relationship to one value, the same attribute in a model and in a view, as
/// ``References(deleteRule:)`` does for many. In a model the property is always `nil` and `$folder` is where its
/// value is reached. In a view, handed `$folder`, it is that value, live. See References.md beside this file.
///
/// ```swift
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Reference(from: \Folder.notes) var folder: Folder?
/// }
///
/// struct NoteFolder: View {
///     @Reference var folder: Folder?
///     init(note: Note) { _folder = note.$folder }
///
///     var body: some View {
///         Picker("Folder", selection: $folder.binding) { … }
///     }
/// }
/// ```
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(_), prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro Reference(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// Makes one value the other side of a property on its target, such as
/// `@Reference(from: \Folder.notes) var folder: Folder?`, as ``Reference(from:)`` describes.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(_), prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro Reference<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferenceMacro")

/// The value one `@Reference` property points at, as ``References`` is for many: inert in a model, where it is
/// `nil` and only says which property of which value it belongs to, and live in a view, where it is that value as the
/// context in the environment has it, drafts included.
///
/// ```swift
/// note.$folder.id              // nil: a model holds no id
/// try note.$folder.insert(folder, using: context)
///
/// // in a view holding `@Reference var folder: Folder?`, set from `note.$folder`
/// $folder.insert(other)           // through the context in the environment
/// Picker("Folder", selection: $folder.binding) { … }
/// ```
///
/// It holds no id: a fetched model's is as empty as one made in code, since a fetch reads no references for it. Equality
/// and hashing compare the address alone, as ``References`` does.
public struct Reference<Target: Codable & Identifiable>: Hashable where Target.ID: Codable & Sendable {
    /// The property's address: the value it belongs to, its zone and its type and property, which a context reads
    /// afresh each time.
    let address: Relationship.Address
    /// What deleting the value it belongs to does to its target, as the attribute says.
    public let deleteRule: Relationship.DeleteRule
    /// The property on `Target` this one answers, its `from:`, such as `"notes"`, or `nil` when it answers nothing.
    public let inverse: String?

    #if canImport(SwiftUI)
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// What the view read last, kept as long as the view, which `update()` reads again before each body.
    @State private var last = LastRead<Target>()
    #endif

    /// Belonging to no value, as a property's storage starts.
    public init() {
        self.init(Relationship.Address(), deleteRule: .nullify, inverse: nil)
    }

    /// The property at `address`, with `deleteRule` and `inverse`.
    init(_ address: Relationship.Address, deleteRule: Relationship.DeleteRule, inverse: String?) {
        self.address = address
        self.deleteRule = deleteRule
        self.inverse = inverse
    }

    /// The value, which the macro's property reads: `nil` in a model, or without a context.
    public var wrappedValue: Target? {
        Relationship.Address.reading?.found = address
        #if canImport(SwiftUI)
        return loaded()
        #else
        return nil
        #endif
    }

    /// The id of the value the property holds, as a view reads it, or `nil` in a model, which holds none. A predicate
    /// reads the property's reference through it:
    ///
    /// ```swift
    /// #Predicate<Note> { $0.$folder.id == folderID }
    /// #Predicate<Note> { $0.$folder.id == nil }
    /// ```
    public var id: Target.ID? { wrappedValue?.id }

    /// Whether a view holds this reference with a context in its environment, so it holds the value there is.
    public var isLive: Bool {
        #if canImport(SwiftUI)
        context != nil
        #else
        false
        #endif
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.address == rhs.address
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(address)
    }
}

extension Reference: Sendable, RelationshipHandle {}

extension Reference {
    /// In a model: the reference of `holder`'s property, addressed by `storage`, which decoding gave the holder's
    /// zone, and stamped with the attribute's rule, so it reaches that property on its own.
    public func held<Description>(by holder: Description.Holder, from storage: _RelationshipStorage<Description>) -> Self
    where Description.Holder: Encodable & Identifiable & Sendable, Description.Holder.ID: Encodable, Description.Target == Target {
        Reference(storage.address(of: holder), deleteRule: Description.deleteRule, inverse: Description.source)
    }

    #if canImport(SwiftUI)
    /// In a view: this reference as the view was handed it.
    public func held<Description>(by holder: Description.Holder, from storage: _RelationshipStorage<Description>) -> Self
    where Description.Holder: View {
        self
    }
    #endif
}

extension Reference {
    /// Points the property at `value`, through the context in the view's environment, replacing the value it held,
    /// and returns `true`, or returns `false` when it changes nothing: when it holds `value` already, or when there is
    /// no context or it refuses, which is a runtime warning. A value the context has none of is inserted with it. The
    /// value let go of follows the rule, as `remove()` describes.
    @MainActor @discardableResult
    public func insert(_ value: Target) -> Bool {
        #if canImport(SwiftUI)
        guard let context else {
            Database<Local>.warn("Reference.insert(_:) has no context. Give the view a database modifier, or use insert(_:using:).")
            return false
        }
        do throws(DatabaseError) { return try insert(value, through: context) } catch {
            context.log(error, "Reference could not insert into \(address.source?.name ?? "?") \(Target.self) \(value.id)")
            return false
        }
        #else
        Database<Local>.warn("Reference.insert(_:) has no context outside a view. Use insert(_:using:).")
        return false
        #endif
    }

    /// Points the property at `value` through `context`, as `insert(_:)` does, wherever it is held, and returns whether
    /// it changed.
    ///
    /// - Throws: `DatabaseError.schema` when this reference belongs to no value's property.
    @MainActor @discardableResult
    public func insert<Server>(_ value: Target, using context: Database<Server>.Context) throws(DatabaseError) -> Bool {
        try insert(value, through: context)
    }

    /// Removes the property's reference, through the context in the view's environment, and returns whether there was
    /// one. Under `.deleteOrphans`, the value let go of is deleted when the context saves if nothing holds it then.
    /// Without a context, or when it refuses, it removes nothing, which is a runtime warning.
    @MainActor @discardableResult
    public func remove() -> Bool {
        #if canImport(SwiftUI)
        guard let context else {
            Database<Local>.warn("Reference.remove() has no context. Give the view a database modifier, or use remove(using:).")
            return false
        }
        do throws(DatabaseError) { return try remove(through: context) } catch {
            context.log(error, "Reference could not remove \(address.source?.name ?? "?")")
            return false
        }
        #else
        Database<Local>.warn("Reference.remove() has no context outside a view. Use remove(using:).")
        return false
        #endif
    }

    /// Removes the property's reference through `context`, as `remove()` does, and returns whether there was one.
    ///
    /// - Throws: `DatabaseError.schema` when this reference belongs to no value's property.
    @MainActor @discardableResult
    public func remove<Server>(using context: Database<Server>.Context) throws(DatabaseError) -> Bool {
        try remove(through: context)
    }

    /// Removes the reference to `value`, through the context in the view's environment, when the property holds that
    /// value, as `References.remove(_:)` does, and returns whether it did. A value it does not hold, such as one
    /// another device has already replaced, is left alone.
    @MainActor @discardableResult
    public func remove(_ value: Target) -> Bool {
        #if canImport(SwiftUI)
        guard let context else {
            Database<Local>.warn("Reference.remove(_:) has no context. Give the view a database modifier, or use remove(_:using:).")
            return false
        }
        do throws(DatabaseError) { return try remove(value.id, through: context) } catch {
            context.log(error, "Reference could not remove \(Target.self) \(value.id) from \(address.source?.name ?? "?")")
            return false
        }
        #else
        Database<Local>.warn("Reference.remove(_:) has no context outside a view. Use remove(_:using:).")
        return false
        #endif
    }

    /// Removes the reference to `value` through `context`, as `remove(_:)` does, and returns whether it did.
    ///
    /// - Throws: `DatabaseError.schema` when this reference belongs to no value's property.
    @MainActor @discardableResult
    public func remove<Server>(_ value: Target, using context: Database<Server>.Context) throws(DatabaseError) -> Bool {
        try remove(value.id, through: context)
    }

    /// Points the property at `value` through `context`, unless it holds it already.
    @MainActor private func insert(_ value: Target, through context: any RecordsContext) throws(DatabaseError) -> Bool {
        guard try context.fetch(address, of: Target.self).values.last?.id != value.id else { return false }
        // A side holding one value lets go of the one it held when it is given another.
        try context.apply(CollectionDifference([.insert(offset: 0, element: value, associatedWith: nil)])!, to: address)
        return true
    }

    /// Removes the reference through `context`, when the property holds a value, or for an `id`, only that value.
    @MainActor private func remove(_ id: Target.ID? = nil, through context: any RecordsContext) throws(DatabaseError) -> Bool {
        guard let held: Target = try context.fetch(address, of: Target.self).values.last else { return false }
        if let id, held.id != id { return false }
        try context.apply(CollectionDifference([.remove(offset: 0, element: held, associatedWith: nil)])!, to: address)
        return true
    }
}

#if canImport(SwiftUI)
extension Reference: DynamicProperty {
    /// Reads the value before the view's body runs, again only when the property's reference or the value changes.
    public func update() {
        let address: Relationship.Address = self.address
        let last: LastRead<Target> = last
        guard let context, address.source != nil else { return }
        MainActor.assumeIsolated {
            do throws(DatabaseError) {
                let zone: Zone = try context.zone(of: address)
                _ = try last.read(from: context, for: address, zone: zone, observingValues: false) { (context) throws(DatabaseError) in
                    try context.fetch(address, of: Target.self)
                }
            } catch {
                context.log(error, "Reference could not fetch \(address.source?.name ?? "?")")
            }
        }
    }

    /// The value `update()` read, the newest the references point at, observing, for the body reading it, the
    /// reference and the value, so the view refreshes when either changes. `nil` without a context.
    private func loaded() -> Target? {
        guard let context, address.source != nil else { return nil }
        let last: LastRead<Target> = last
        // Views read it on the main actor, which a property's requirements cannot say.
        nonisolated(unsafe) var value: Target?
        MainActor.assumeIsolated {
            guard let observed: Observed<Target> = last.observed else { return }
            _ = context.isCurrent(observed.stamp, observing: true)
            if let stamp = observed.stamps.last { _ = context.isCurrent(stamp, observing: true) }
            value = observed.values.last
        }
        return value
    }

    /// A binding to the value, as a `Picker`'s selection or a detail view's: setting a value with the same id drafts
    /// the edit of the value itself, one with another id points the property at it, as `insert(_:)` does, and `nil`
    /// removes the reference, as `remove()` does. Each goes through the context in the environment, and without one
    /// changes nothing, which is a runtime warning.
    ///
    /// ```swift
    /// Picker("Folder", selection: $folder.binding) {
    ///     Text("None").tag(Folder?.none)
    ///     ForEach(folders) { Text($0.name).tag(Optional($0)) }
    /// }
    /// ```
    @MainActor public var binding: Binding<Target?> {
        Binding(get: { @MainActor in wrappedValue }, set: { @MainActor (newValue: Target?) in
            guard let newValue else {
                remove()
                return
            }
            guard newValue.id == wrappedValue?.id else {
                insert(newValue)
                return
            }
            guard let context else {
                return Database<Local>.warn("A Reference binding has no context. Give the view a database modifier.")
            }
            do throws(DatabaseError) { try context.insert(newValue, zone: context.zone(of: address)) } catch {
                context.log(error, "Reference could not edit \(Target.self) \(newValue.id)")
            }
        })
    }
}
#endif

extension Reference: Codable {
    /// No reference: only a property's storage is decoded, and its keyed `decode` reads nothing.
    public init(from decoder: any Decoder) throws {
        self.init()
    }

    /// Writes nothing: only a property's storage is encoded, and its keyed `encode` leaves it out.
    public func encode(to encoder: any Encoder) throws {}
}

// Synthesized `Codable` calls these instead of the generic methods, so a `@Reference` property's storage is never
// read from JSON or written, and a schema never sees it. Its `_relationship_` marker carries it into the schema.
extension KeyedDecodingContainer {
    /// No reference, reading nothing.
    public func decode<Target>(_ type: Reference<Target>.Type, forKey key: Key) throws -> Reference<Target> {
        Reference()
    }
}

extension KeyedEncodingContainer {
    /// Writes nothing.
    public mutating func encode<Target>(_ value: Reference<Target>, forKey key: Key) throws {}
}

extension Database {
    /// The value the `@Reference` property at `keyPath` of the value with `holderID` in `zone` points at, or `nil`,
    /// without fetching the holder:
    ///
    /// ```swift
    /// let folder: Folder? = try database.fetch(\Note.$folder, of: noteID)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `Holder` has no placeholder to name the property by.
    public func fetch<Holder: Decodable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, Reference<T>>, of holderID: some Encodable, in zone: Zone = .default
    ) throws(DatabaseError) -> T? where T.ID: Codable & Sendable {
        // The newest, should two devices each have set one.
        guard let id: T.ID = try ids(at: keyPath.address(of: holderID, in: zone), of: T.self).last else { return nil }
        return try fetch(T.self, id: id, in: zone)
    }
}

extension Database {
    /// The value the `@Reference` property at `keyPath` of `holder` points at, as saved, or `nil`:
    ///
    /// ```swift
    /// let folder: Folder? = try database.fetch(\.folder, of: note)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `keyPath` names no `@Reference` property of `Holder`.
    public func fetch<Holder: Encodable & Identifiable & Sendable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, T?>, of holder: Holder
    ) throws(DatabaseError) -> T? where Holder.ID: Encodable, T.ID: Codable & Sendable {
        let address: Relationship.Address = try holder.address(at: keyPath)
        let zone: Zone = address.zone.flatMap { try? $0.decode(Zone.self) } ?? .default
        // The newest, should two devices each have set one.
        guard let id: T.ID = try ids(at: address, of: T.self).last else { return nil }
        return try fetch(T.self, id: id, in: zone)
    }
}

extension Database.Context {
    /// The value the `@Reference` property at `keyPath` of `holder` points at, as this context has it now, drafts
    /// included, or `nil`, as `fetch(holder.$folder)` reads it:
    ///
    /// ```swift
    /// let folder: Folder? = try context.fetch(\.folder, of: note)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `keyPath` names no `@Reference` property of `Holder`.
    public func fetch<Holder: Encodable & Identifiable & Sendable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, T?>, of holder: Holder
    ) throws(DatabaseError) -> T? where Holder.ID: Encodable, T.ID: Codable & Sendable {
        observing(try read(try holder.address(at: keyPath), of: T.self)).first
    }

    /// A model's `note.folder` is always `nil`, since a model holds no references, only where they are.
    @available(*, unavailable, message: "A model holds no references. Fetch note.$folder, or fetch(\\.folder, of: note).")
    public func fetch<T: Codable & Identifiable>(_ value: T?) -> T? { value }
}

extension Database.Context {
    /// The value the `@Reference` property at `keyPath` of the value with `holderID` in `zone` points at, as this
    /// context has it now, drafts included, or `nil`, without fetching the holder:
    ///
    /// ```swift
    /// let folder: Folder? = try context.fetch(\Note.$folder, of: noteID)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `Holder` has no placeholder to name the property by.
    public func fetch<Holder: Decodable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, Reference<T>>, of holderID: some Encodable, in zone: Zone = .default
    ) throws(DatabaseError) -> T? where T.ID: Codable & Sendable {
        observing(try read(try keyPath.address(of: holderID, in: zone), of: T.self)).first
    }

    /// The value `reference` points at, as this context has it now, drafts included, or `nil`: what a view holding it
    /// shows.
    ///
    /// ```swift
    /// let folder: Folder? = try context.fetch(note.$folder)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `reference` belongs to no value's property, as a view's storage before it
    ///   is handed one.
    public func fetch<T: Codable & Identifiable>(_ reference: Reference<T>) throws(DatabaseError) -> T? where T.ID: Codable & Sendable {
        observing(try read(reference.address, of: T.self)).first
    }
}
