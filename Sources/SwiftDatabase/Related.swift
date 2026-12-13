import Synchronization
import Versioning
#if canImport(SwiftUI)
public import SwiftUI
#endif

/// Makes `var folder: Folder?` a relationship to one value, the same attribute in a model and in a view, as
/// ``Relationships(deleteRule:)`` does for many. In a model the property is always `nil` and `$folder` is where its
/// value is reached. In a view, handed `$folder`, it is that value, live. See Relationships.md beside this file.
///
/// ```swift
/// struct Note: Codable, Identifiable {
///     var id: String
///     @Relationship(from: \Folder.notes) var folder: Folder?
/// }
///
/// struct NoteFolder: View {
///     @Relationship var folder: Folder?
///     init(note: Note) { _folder = note.$folder }
///
///     var body: some View {
///         Picker("Folder", selection: $folder.binding) { … }
///     }
/// }
/// ```
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(_), prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro Relationship(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// Makes one value the other side of a property on its target, such as
/// `@Relationship(from: \Folder.notes) var folder: Folder?`, as ``Reference(from:)`` describes.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(_), prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro Relationship<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "RelationshipMacro")

/// The value one `@Relationship` property points at, as ``Relationships`` is for many: inert in a model, where it is
/// `nil` and only says which property of which value it belongs to, and live in a view, where it is that value as the
/// context in the environment has it, drafts included.
///
/// ```swift
/// note.$folder.id              // the folder's id, as the note was fetched
/// try note.$folder.insert(folder, using: context)
///
/// // in a view holding `@Relationship var folder: Folder?`, set from `note.$folder`
/// $folder.insert(other)           // through the context in the environment
/// Picker("Folder", selection: $folder.binding) { … }
/// ```
///
/// Equality and hashing compare the references alone, so a model holding one stays `Hashable`.
public struct Related<Target: Codable & Identifiable>: Hashable where Target.ID: Codable & Sendable {
    /// The references of the property, the newest of which is the one it holds.
    let references: References<Target>
    /// What deleting the value it belongs to does to its target, as the attribute says.
    public let deleteRule: Relationship.DeleteRule
    /// The property on `Target` this one answers, its `from:`, such as `"notes"`, or `nil` when it answers nothing.
    public let inverse: String?

    #if canImport(SwiftUI)
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// What the view read last, kept as long as the view, which `update()` reads again before each body.
    @State private var last = LastRead<Target>()
    #endif

    /// No reference, belonging to no value, as a property's storage starts.
    public init() {
        self.init(References(), deleteRule: .nullify, inverse: nil)
    }

    /// `references`, read from a property with `deleteRule` and `inverse`.
    init(_ references: References<Target>, deleteRule: Relationship.DeleteRule, inverse: String?) {
        self.references = references
        self.deleteRule = deleteRule
        self.inverse = inverse
    }

    /// The value, which the macro's property reads: `nil` in a model, or without a context.
    public var wrappedValue: Target? {
        #if canImport(SwiftUI)
        return loaded()
        #else
        return nil
        #endif
    }

    /// The target's id, as the property's reference held it when its value was read: a fetched model's, as the
    /// database saved it, or `nil` for a value made in code. A predicate reads the property through it:
    ///
    /// ```swift
    /// #Predicate<Note> { $0.$folder.id == folderID }
    /// #Predicate<Note> { $0.$folder.id == nil }
    /// ```
    public var id: Target.ID? { references.ids.last }

    /// Whether a view holds this relationship with a context in its environment, so it holds the value there is.
    public var isLive: Bool {
        #if canImport(SwiftUI)
        context != nil
        #else
        false
        #endif
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.references == rhs.references
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(references)
    }
}

extension Related: Sendable {}

extension Related {
    /// In a model: the relationship of `holder`'s property, read from `storage`, which decoding filled with its
    /// references, and stamped with the attribute's rule, so it reaches that property on its own.
    public func held<Description>(by holder: Description.Holder, from storage: _RelationshipStorage<Description>) -> Self
    where Description.Holder: Encodable & Identifiable & Sendable, Description.Holder.ID: Encodable, Description.Target == Target {
        Related(storage.references(of: holder), deleteRule: Description.deleteRule, inverse: Description.source)
    }

    #if canImport(SwiftUI)
    /// In a view: this relationship as the view was handed it.
    public func held<Description>(by holder: Description.Holder, from storage: _RelationshipStorage<Description>) -> Self
    where Description.Holder: View {
        self
    }
    #endif
}

extension Related {
    /// Points the property at `value`, through the context in the view's environment, replacing the value it held,
    /// and returns `true`, or returns `false` when it changes nothing: when it holds `value` already, or when there is
    /// no context or it refuses, which is a runtime warning. A value the context has none of is inserted with it. The
    /// value let go of follows the rule, as `remove()` describes.
    @MainActor @discardableResult
    public func insert(_ value: Target) -> Bool {
        #if canImport(SwiftUI)
        guard let context else {
            Database<Local>.warn("Related.insert(_:) has no context. Give the view a database modifier, or use insert(_:using:).")
            return false
        }
        do throws(DatabaseError) { return try insert(value, through: context) } catch {
            context.log(error, "Related could not insert into \(references.source?.name ?? "?") \(Target.self) \(value.id)")
            return false
        }
        #else
        Database<Local>.warn("Related.insert(_:) has no context outside a view. Use insert(_:using:).")
        return false
        #endif
    }

    /// Points the property at `value` through `context`, as `insert(_:)` does, wherever it is held, and returns whether
    /// it changed.
    ///
    /// - Throws: `DatabaseError.schema` when this relationship belongs to no value's property.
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
            Database<Local>.warn("Related.remove() has no context. Give the view a database modifier, or use remove(using:).")
            return false
        }
        do throws(DatabaseError) { return try remove(through: context) } catch {
            context.log(error, "Related could not remove \(references.source?.name ?? "?")")
            return false
        }
        #else
        Database<Local>.warn("Related.remove() has no context outside a view. Use remove(using:).")
        return false
        #endif
    }

    /// Removes the property's reference through `context`, as `remove()` does, and returns whether there was one.
    ///
    /// - Throws: `DatabaseError.schema` when this relationship belongs to no value's property.
    @MainActor @discardableResult
    public func remove<Server>(using context: Database<Server>.Context) throws(DatabaseError) -> Bool {
        try remove(through: context)
    }

    /// Removes the reference to `value`, through the context in the view's environment, when the property holds that
    /// value, as `Relationships.remove(_:)` does, and returns whether it did. A value it does not hold, such as one
    /// another device has already replaced, is left alone.
    @MainActor @discardableResult
    public func remove(_ value: Target) -> Bool {
        #if canImport(SwiftUI)
        guard let context else {
            Database<Local>.warn("Related.remove(_:) has no context. Give the view a database modifier, or use remove(_:using:).")
            return false
        }
        do throws(DatabaseError) { return try remove(value.id, through: context) } catch {
            context.log(error, "Related could not remove \(Target.self) \(value.id) from \(references.source?.name ?? "?")")
            return false
        }
        #else
        Database<Local>.warn("Related.remove(_:) has no context outside a view. Use remove(_:using:).")
        return false
        #endif
    }

    /// Removes the reference to `value` through `context`, as `remove(_:)` does, and returns whether it did.
    ///
    /// - Throws: `DatabaseError.schema` when this relationship belongs to no value's property.
    @MainActor @discardableResult
    public func remove<Server>(_ value: Target, using context: Database<Server>.Context) throws(DatabaseError) -> Bool {
        try remove(value.id, through: context)
    }

    /// Points the property at `value` through `context`, unless it holds it already.
    @MainActor private func insert(_ value: Target, through context: any RecordsContext) throws(DatabaseError) -> Bool {
        guard try context.fetch(references).values.last?.id != value.id else { return false }
        // A side holding one value lets go of the one it held when it is given another.
        try context.apply(CollectionDifference([.insert(offset: 0, element: value, associatedWith: nil)])!, to: references)
        return true
    }

    /// Removes the reference through `context`, when the property holds a value, or for an `id`, only that value.
    @MainActor private func remove(_ id: Target.ID? = nil, through context: any RecordsContext) throws(DatabaseError) -> Bool {
        guard let held: Target = try context.fetch(references).values.last, id == nil || held.id == id else { return false }
        try context.apply(CollectionDifference([.remove(offset: 0, element: held, associatedWith: nil)])!, to: references)
        return true
    }
}

#if canImport(SwiftUI)
extension Related: DynamicProperty {
    /// Reads the value before the view's body runs, again only when the property's reference or the value changes.
    public func update() {
        let references: References<Target> = references
        let last: LastRead<Target> = last
        guard let context, references.source != nil else { return }
        MainActor.assumeIsolated {
            do throws(DatabaseError) {
                let zone: Zone = try context.zone(of: references)
                _ = try last.read(from: context, for: references, zone: zone, observingValues: false) { (context) throws(DatabaseError) in
                    try context.fetch(references)
                }
            } catch {
                context.log(error, "Related could not fetch \(references.source?.name ?? "?")")
            }
        }
    }

    /// The value `update()` read, the newest the references point at, observing, for the body reading it, the
    /// reference and the value, so the view refreshes when either changes. `nil` without a context.
    private func loaded() -> Target? {
        guard let context, references.source != nil else { return nil }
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
                return Database<Local>.warn("A Related binding has no context. Give the view a database modifier.")
            }
            do throws(DatabaseError) { try context.insert(newValue, zone: context.zone(of: references)) } catch {
                context.log(error, "Related could not edit \(Target.self) \(newValue.id)")
            }
        })
    }
}
#endif

extension Related: Codable {
    /// No reference: only a property's storage is decoded, and its keyed `decode` reads nothing.
    public init(from decoder: any Decoder) throws {
        self.init()
    }

    /// Writes nothing: only a property's storage is encoded, and its keyed `encode` leaves it out.
    public func encode(to encoder: any Encoder) throws {}
}

// Synthesized `Codable` calls these instead of the generic methods, so a `@Relationship` property's storage is never
// read from JSON or written, and a schema never sees it. Its `_relationship_` marker carries it into the schema.
extension KeyedDecodingContainer {
    /// No reference, reading nothing.
    public func decode<Target>(_ type: Related<Target>.Type, forKey key: Key) throws -> Related<Target> {
        Related()
    }
}

extension KeyedEncodingContainer {
    /// Writes nothing.
    public mutating func encode<Target>(_ value: Related<Target>, forKey key: Key) throws {}
}

extension KeyPath where Root: Decodable {
    /// The type and property name of the `@Relationship` property this key path reads, such as `("Note", "folder")`
    /// for `\Note.$folder`, read from a placeholder value, as the `Relationships` overload does.
    func relationshipEnd<Target>() -> (type: String, path: String)? where Value == Related<Target> {
        let key = RelationshipKeyPath(self)
        if let cached = relationshipEnds.withLock({ $0[key] }) { return cached }
        let found: (type: String, path: String)? = (try? JSONSchema.placeholder(for: Root.self).value).flatMap { placeholder in
            placeholder[keyPath: self].references.source.flatMap { source in source.path.map { (source.type, $0) } }
        }
        relationshipEnds.withLock { $0[key] = found }
        return found
    }

    /// The relationship of the value of `Root` with `id` in `zone` that this key path reads, such as `\Note.$folder`,
    /// as that value's `$folder` holds it, without the value itself.
    ///
    /// - Throws: `DatabaseError.schema` when `Root` has no placeholder to name the property by.
    func related<Target>(of id: some Encodable, in zone: Zone) throws(DatabaseError) -> Related<Target> where Value == Related<Target> {
        guard let end = relationshipEnd() else {
            throw .schema("\(Root.self) cannot be decoded as a placeholder, so \(self) names no @Relationship property.")
        }
        let source = Relationship.Reference.Path(type: end.type, path: end.path, id: JSONRepresentation(identifier: id))
        return Related(References(source: source, zone: try? JSONRepresentation(zone)), deleteRule: .nullify, inverse: nil)
    }
}

extension Database {
    /// The value the `@Relationship` property at `keyPath` of the value with `holderID` in `zone` points at, or `nil`,
    /// without fetching the holder:
    ///
    /// ```swift
    /// let folder: Folder? = try database.fetch(\Note.$folder, of: noteID)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `Holder` has no placeholder to name the property by.
    public func fetch<Holder: Decodable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, Related<T>>, of holderID: some Encodable, in zone: Zone = .default
    ) throws(DatabaseError) -> T? where T.ID: Codable & Sendable {
        let related: Related<T> = try keyPath.related(of: holderID, in: zone)
        // Set by `related(of:in:)`, which names the holder.
        let source: Relationship.Reference.Path = related.references.source!
        let saved: [Relationship.Reference] = try references(of: [Snapshot.ID(type: source.type, id: JSONRepresentation(identifier: holderID), zone: zone)])
        return try fetch(References<T>(saved, from: source, zone: related.references.zone)).last
    }
}

extension Database.Context {
    /// The value the `@Relationship` property at `keyPath` of the value with `holderID` in `zone` points at, as this
    /// context has it now, drafts included, or `nil`, without fetching the holder:
    ///
    /// ```swift
    /// let folder: Folder? = try context.fetch(\Note.$folder, of: noteID)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `Holder` has no placeholder to name the property by.
    public func fetch<Holder: Decodable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, Related<T>>, of holderID: some Encodable, in zone: Zone = .default
    ) throws(DatabaseError) -> T? where T.ID: Codable & Sendable {
        try fetch(try keyPath.related(of: holderID, in: zone))
    }

    /// The value `related` points at, as this context has it now, drafts included, or `nil`: what a view holding it
    /// shows.
    ///
    /// ```swift
    /// let folder: Folder? = try context.fetch(note.$folder)
    /// ```
    public func fetch<T: Codable & Identifiable>(_ related: Related<T>) throws(DatabaseError) -> T? where T.ID: Codable & Sendable {
        try fetch(related.references).last
    }
}
