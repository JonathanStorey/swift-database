public import Foundation
import Synchronization
import Versioning
#if canImport(SwiftUI)
public import SwiftUI
#endif

/// Makes `var notes: [Note]` a reference to many values, the same attribute in a model and in a view. In a model the
/// property is always empty and `$notes` is where its values are reached. In a view, handed `$notes`, it is those
/// values, live. See References.md beside this file.
///
/// ```swift
/// struct Folder: Codable, Identifiable {
///     var id: String
///     @References(deleteRule: .cascade) var notes: [Note]
/// }
///
/// struct Note: Codable, Identifiable {
///     var id: String
///     @References(from: \Folder.notes) var folders: [Folder]
/// }
///
/// struct FolderNotes: View {
///     @References var notes: [Note]
///     init(folder: Folder) { _notes = folder.$notes }
///
///     var body: some View {
///         List($notes) { note in Text(note.title) }
///     }
/// }
/// ```
///
/// `deleteRule` says what deleting the holder does, as ``Relationship/DeleteRule`` describes, and `from:` makes the
/// property the other side of a property on its target, which must point back at this property's type. The property is
/// stored as its address alone, never in the holder's JSON, which a server never sees: the database keeps each
/// reference as a row of its own.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(_), prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro References(deleteRule: Relationship.DeleteRule = .nullify) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferencesMacro")

/// Makes a list the other side of a property on its target, such as
/// `@References(from: \Note.tags) var notes: [Note]`. On a type pointing at itself, `\Contact.self` makes the property
/// its own other side, so that its references read the same from either end.
@attached(accessor, names: named(get))
@attached(peer, names: prefixed(_), prefixed(`$`), prefixed(_relationship_), prefixed(_Relationship_))
public macro References<Root>(from inverse: PartialKeyPath<Root>) =
    #externalMacro(module: "SwiftDatabaseMacros", type: "ReferencesMacro")

/// The values one `@References` property points at, in the order they were added: inert in a model, where it is
/// empty and only says which property of which value it belongs to, and live in a view, where it is those values as the
/// context in the environment has them, drafts included.
///
/// ```swift
/// folder.$notes.isEmpty        // true: a model never holds the values
/// folder.$notes.deleteRule     // .cascade, as the attribute says
/// try folder.$notes.insert(note, using: context)
///
/// // in a view holding `@References var notes: [Note]`, set from `folder.$notes`
/// $notes.count                 // how many notes the folder has now
/// $notes.insert(note)          // through the context in the environment
/// ```
///
/// A view reads every value at once, with one query for the references and one for their values, and again only when
/// a reference of this property or one of its values changes. A reference whose value is missing, being deleted
/// elsewhere or not yet synced, is left out, so `count` is always the number of values there are to show.
///
/// It holds no ids: a fetched model's is as empty as one made in code, since a fetch reads no references. Equality and
/// hashing compare the address alone, the property and the value and zone it belongs to, so a model holding one stays
/// `Hashable`, and two models' are equal only when they are the same value's.
public struct References<Target: Codable & Identifiable>: RandomAccessCollection, Hashable where Target.ID: Codable & Sendable {
    /// The property's address: the value it belongs to, its zone and its type and property, which a context reads
    /// afresh each time.
    let address: Relationship.Address
    /// What deleting the value they belong to does to its targets, as the attribute says.
    public let deleteRule: Relationship.DeleteRule
    /// The property on `Target` this one answers, its `from:`, such as `"notes"`, or `"self"`, or `nil` when it answers
    /// nothing.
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

    /// The values, as `[Target]`, which the macro's property reads.
    public var wrappedValue: [Target] {
        Relationship.Address.reading?.found = address
        #if canImport(SwiftUI)
        return loaded(observing: nil)
        #else
        return []
        #endif
    }

    public var startIndex: Int { 0 }

    public var endIndex: Int {
        #if canImport(SwiftUI)
        return loaded(observing: 0..<0).count
        #else
        return 0
        #endif
    }

    /// The value at `position`, observed for whoever reads it, such as a row.
    public subscript(position: Int) -> Target {
        #if canImport(SwiftUI)
        return loaded(observing: position..<position + 1)[position]
        #else
        preconditionFailure("A model's References holds no values.")
        #endif
    }

    /// Whether a view holds these references with a context in its environment, so they hold the values there are.
    /// A model's never do, and a view's without a `database` modifier, as in a preview, do not either.
    public var isLive: Bool {
        #if canImport(SwiftUI)
        context != nil
        #else
        false
        #endif
    }

    /// Compares the address: the property, and the value and zone it belongs to.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.address == rhs.address
    }

    /// Hashes the address.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(address)
    }
}

extension References: Sendable, RelationshipHandle {}

/// `References` or `Reference`: the handle of one property, which holds only its address.
protocol RelationshipHandle {
    associatedtype Target: Codable & Identifiable where Target.ID: Codable & Sendable
    /// The property's address.
    var address: Relationship.Address { get }
}

extension References {
    /// In a model: the references of `holder`'s property, addressed by `storage`, which decoding gave the holder's
    /// zone, and stamped with the attribute's rule, so they reach that property on their own.
    public func held<Description>(by holder: Description.Holder, from storage: _RelationshipStorage<Description>) -> Self
    where Description.Holder: Encodable & Identifiable & Sendable, Description.Holder.ID: Encodable, Description.Target == Target {
        References(storage.address(of: holder), deleteRule: Description.deleteRule, inverse: Description.source)
    }

    #if canImport(SwiftUI)
    /// In a view: these references as the view was handed them.
    public func held<Description>(by holder: Description.Holder, from storage: _RelationshipStorage<Description>) -> Self
    where Description.Holder: View {
        self
    }
    #endif
}

extension References {
    /// Adds a reference to `value` after the others, through the context in the view's environment, and returns `true`,
    /// or returns `false` when it adds nothing: when `value` is already here, where it keeps its place, as
    /// `Set.insert(_:)` reports a member it has, or when there is no context or it refuses, which is a runtime warning.
    /// A value the context has none of is inserted with it.
    @MainActor @discardableResult
    public func insert(_ value: Target) -> Bool {
        #if canImport(SwiftUI)
        guard let context else {
            Database<Local>.warn("References.insert(_:) has no context. Give the view a database modifier, or use insert(_:using:).")
            return false
        }
        do throws(DatabaseError) { return try insert(value, through: context) } catch {
            context.log(error, "References could not insert \(Target.self) \(value.id) into \(address.source?.name ?? "?")")
            return false
        }
        #else
        Database<Local>.warn("References.insert(_:) has no context outside a view. Use insert(_:using:).")
        return false
        #endif
    }

    /// Adds a reference to `value` after the others through `context`, as `insert(_:)` does, wherever it is held, and
    /// returns whether it added one.
    ///
    /// - Throws: `DatabaseError.schema` when these references belong to no value's property.
    @MainActor @discardableResult
    public func insert<Server>(_ value: Target, using context: Database<Server>.Context) throws(DatabaseError) -> Bool {
        try insert(value, through: context)
    }

    /// Removes the reference to `value`, through the context in the view's environment, and returns whether there was
    /// one. Both values stay, unless the property is `.deleteOrphans` and nothing holds `value` when the context saves.
    /// Without a context, or when it refuses, it removes nothing, which is a runtime warning.
    @MainActor @discardableResult
    public func remove(_ value: Target) -> Bool {
        #if canImport(SwiftUI)
        guard let context else {
            Database<Local>.warn("References.remove(_:) has no context. Give the view a database modifier, or use remove(_:using:).")
            return false
        }
        do throws(DatabaseError) { return try remove(value, through: context) } catch {
            context.log(error, "References could not remove \(Target.self) \(value.id) from \(address.source?.name ?? "?")")
            return false
        }
        #else
        Database<Local>.warn("References.remove(_:) has no context outside a view. Use remove(_:using:).")
        return false
        #endif
    }

    /// Removes the references to the values shown at `offsets`, as `remove(_:)` removes each, for `onDelete`, and returns
    /// whether it removed any:
    ///
    /// ```swift
    /// ForEach(tags) { Text($0.name) }
    ///     .onDelete { $tags.remove(atOffsets: $0) }
    /// ```
    @MainActor @discardableResult
    public func remove(atOffsets offsets: IndexSet) -> Bool {
        // Read every value first, since each removal changes what the offsets point at.
        let values: [Target] = offsets.compactMap { $0 < endIndex ? self[$0] : nil }
        return values.reduce(false) { removed, value in remove(value) || removed }
    }

    /// Removes the reference to `value` through `context`, as `remove(_:)` does, and returns whether there was one.
    ///
    /// - Throws: `DatabaseError.schema` when these references belong to no value's property.
    @MainActor @discardableResult
    public func remove<Server>(_ value: Target, using context: Database<Server>.Context) throws(DatabaseError) -> Bool {
        try remove(value, through: context)
    }

    /// Adds `value` last through `context`, unless the property holds it already.
    @MainActor private func insert(_ value: Target, through context: any RecordsContext) throws(DatabaseError) -> Bool {
        guard try !context.fetch(address, of: Target.self).values.contains(where: { $0.id == value.id }) else { return false }
        // A reference's place is when it is added, so the offset is not read.
        try context.apply(CollectionDifference([.insert(offset: 0, element: value, associatedWith: nil)])!, to: address)
        return true
    }

    /// Removes `value` through `context`, when the property holds it.
    @MainActor private func remove(_ value: Target, through context: any RecordsContext) throws(DatabaseError) -> Bool {
        guard try context.fetch(address, of: Target.self).values.contains(where: { $0.id == value.id }) else { return false }
        try context.apply(CollectionDifference([.remove(offset: 0, element: value, associatedWith: nil)])!, to: address)
        return true
    }
}

#if canImport(SwiftUI)
extension References: DynamicProperty {
    /// Reads the values before the view's body runs: the ones read last, each changed one read again, while the
    /// property's references hold, or else all of them afresh.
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
                context.log(error, "References could not fetch \(address.source?.name ?? "?")")
            }
        }
    }

    /// The values `update()` read, observing, for the body reading them, which values there are and the values at
    /// `positions`, or every value for `nil`, so the view refreshes when a reference of the property, or one of those
    /// values, changes. None without a context.
    fileprivate func loaded(observing positions: Range<Int>?) -> [Target] {
        guard let context, address.source != nil else { return [] }
        let last: LastRead<Target> = last
        // Views read it on the main actor, which a collection's requirements cannot say.
        nonisolated(unsafe) var values: [Target] = []
        MainActor.assumeIsolated {
            guard let observed: Observed<Target> = last.observed else { return }
            _ = context.isCurrent(observed.stamp, observing: true)
            for position in positions ?? observed.stamps.indices where observed.stamps.indices.contains(position) {
                _ = context.isCurrent(observed.stamps[position], observing: true)
            }
            values = observed.values
        }
        return values
    }

    /// A binding to `value`, found again by its id each time it is read, which drafts each edit of the value itself
    /// through the context in the environment, in the zone of the value the references belong to. Once the property
    /// no longer holds it, reading gives the value last seen. An edit changing the id changes nothing, which is a
    /// runtime warning: which values the property holds changes through `insert(_:)` and `remove(_:)`.
    @MainActor fileprivate func binding(to value: Target) -> Binding<Target> {
        let id: Target.ID = value.id
        return Binding(get: { @MainActor in
            // Found by id, since another value added or removed moves it.
            guard let position: Int = last.observed?.values.firstIndex(where: { $0.id == id }) else { return value }
            return loaded(observing: position..<position + 1)[position]
        }, set: { @MainActor (newValue: Target) in
            guard newValue.id == id else {
                return Database<Local>.warn("A References binding cannot change \(Target.self) \(id) into \(newValue.id). Use insert(_:) and remove(_:).")
            }
            guard let context else {
                return Database<Local>.warn("A References binding has no context. Give the view a database modifier.")
            }
            do throws(DatabaseError) { try context.insert(newValue, zone: context.zone(of: address)) } catch {
                context.log(error, "References could not edit \(Target.self) \(id)")
            }
        })
    }
}

extension ForEach where Content: View {
    /// A view for each value of a `@References` property, given a binding that edits the value itself as a draft,
    /// as SwiftUI's own `ForEach` does for a `Binding` to a collection, but finding each value by its id rather than
    /// its position.
    ///
    /// ```swift
    /// ForEach($tags) { $tag in TextField("Name", text: $tag.name) }
    /// ```
    ///
    /// Each row reads its value through its binding, so an edit refreshes that row alone, not the list. An edit that
    /// changes the id changes nothing, which is a runtime warning.
    @MainActor public init<Target>(_ relationships: References<Target>, @ViewBuilder content: @escaping (Binding<Target>) -> Content)
    where Data == [Target.ID], ID == Target.ID {
        // Observes which values there are, not each value: each row's binding observes its own.
        let values: [Target] = relationships.loaded(observing: 0..<0)
        let byID: [Target.ID: Target] = Dictionary(values.map { ($0.id, $0) }) { first, _ in first }
        self.init(values.map(\.id), id: \.self) { id in
            // Every id laid out is one of `values`.
            content(relationships.binding(to: byID[id]!))
        }
    }
}

extension List where SelectionValue == Never {
    /// A list of a row for each value of a `@References` property, given a binding that edits the value itself as a
    /// draft, as the matching `ForEach` initializer does.
    ///
    /// ```swift
    /// List($tags) { $tag in TextField("Name", text: $tag.name) }
    /// ```
    @MainActor public init<Target, RowContent: View>(
        _ relationships: References<Target>, @ViewBuilder rowContent: @escaping (Binding<Target>) -> RowContent
    ) where Content == ForEach<[Target.ID], Target.ID, RowContent> {
        self.init { ForEach(relationships, content: rowContent) }
    }
}
#endif

extension References: Codable {
    /// No references: only a property's storage is decoded, and its keyed `decode` reads nothing.
    public init(from decoder: any Decoder) throws {
        self.init()
    }

    /// Writes nothing: only a property's storage is encoded, and its keyed `encode` leaves it out.
    public func encode(to encoder: any Encoder) throws {}
}

// Synthesized `Codable` calls these instead of the generic methods, so a `@References` property's storage is never
// read from JSON or written, and a schema never sees it. Its `_relationship_` marker carries it into the schema.
extension KeyedDecodingContainer {
    /// No references, reading nothing.
    public func decode<Target>(_ type: References<Target>.Type, forKey key: Key) throws -> References<Target> {
        References()
    }
}

extension KeyedEncodingContainer {
    /// Writes nothing.
    public mutating func encode<Target>(_ value: References<Target>, forKey key: Key) throws {}
}

extension KeyPath where Root: Decodable {
    /// The type and property name of the `@References` or `@Reference` property this key path reads, such as
    /// `("Book", "authors")` for `\Book.$authors`, read from a placeholder value, whose `$authors` names its own
    /// property, or `nil` when the type has no placeholder. Each key path is looked up once.
    func relationshipEnd() -> (type: String, path: String)? where Value: RelationshipHandle {
        let key = RelationshipKeyPath(self)
        if let cached = relationshipEnds.withLock({ $0[key] }) { return cached }
        let found: (type: String, path: String)? = (try? JSONSchema.placeholder(for: Root.self).value).flatMap { placeholder in
            placeholder[keyPath: self].address.source.flatMap { source in source.path.map { (source.type, $0) } }
        }
        relationshipEnds.withLock { $0[key] = found }
        return found
    }

    /// The address of the property this key path reads, such as `\Book.$authors`, in the value of `Root` with `id` in
    /// `zone`, without the value itself.
    ///
    /// - Throws: `DatabaseError.schema` when `Root` has no placeholder to name the property by.
    func address(of id: some Encodable, in zone: Zone) throws(DatabaseError) -> Relationship.Address where Value: RelationshipHandle {
        guard let end = relationshipEnd() else {
            throw .schema("\(Root.self) cannot be decoded as a placeholder, so \(self) names no @References or @Reference property.")
        }
        let source = Relationship.Reference.Path(type: end.type, path: end.path, id: JSONRepresentation(identifier: id))
        return Relationship.Address(source: source, zone: try? JSONRepresentation(zone))
    }
}

/// The property each `@References` or `@Reference` key path was found to read, or `nil` when it has none.
let relationshipEnds = Mutex<[RelationshipKeyPath: (type: String, path: String)?]>([:])

/// A key path as a cache key. A key path is immutable once made, so sharing one between threads is safe.
struct RelationshipKeyPath: Hashable, @unchecked Sendable {
    let keyPath: AnyKeyPath

    init(_ keyPath: AnyKeyPath) {
        self.keyPath = keyPath
    }
}

extension Database {
    /// The values the `@References` property at `keyPath` of the value with `holderID` in `zone` points at, in the
    /// order they were added, leaving out any deleted one, without fetching the holder:
    ///
    /// ```swift
    /// let books: [Book] = try database.fetch(\Author.$books, of: 1)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `Holder` has no placeholder to name the property by.
    public func fetch<Holder: Decodable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, References<T>>, of holderID: some Encodable, in zone: Zone = .default
    ) throws(DatabaseError) -> [T] where T.ID: Codable & Sendable {
        try fetch(T.self, ids: try ids(at: keyPath.address(of: holderID, in: zone), of: T.self), in: zone)
    }

    /// The values the `@References` property at `keyPath` of `holder` points at, as saved, in the order they were added:
    ///
    /// ```swift
    /// let tags: [Tag] = try database.fetch(\.tags, of: note)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `keyPath` names no `@References` property of `Holder`.
    public func fetch<Holder: Encodable & Identifiable & Sendable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, [T]>, of holder: Holder
    ) throws(DatabaseError) -> [T] where Holder.ID: Encodable, T.ID: Codable & Sendable {
        let address: Relationship.Address = try holder.address(at: keyPath)
        let zone: Zone = address.zone.flatMap { try? $0.decode(Zone.self) } ?? .default
        return try fetch(T.self, ids: try ids(at: address, of: T.self), in: zone)
    }

    /// The ids of `type` the property at `address` holds, in the order they were added, as saved.
    func ids<T: Identifiable>(at address: Relationship.Address, of type: T.Type) throws(DatabaseError) -> [T.ID] where T.ID: Codable & Sendable {
        // Set by `address(of:in:)`, which names the holder.
        let source: Relationship.Reference.Path = address.source!
        let zone: Zone = address.zone.flatMap { try? $0.decode(Zone.self) } ?? .default
        return address.ids(of: type, in: try references(of: [Snapshot.ID(type: source.type, stored: source.id, zone: zone)]))
    }

    /// The values of `type` with `ids` in `zone`, in the order of `ids`, leaving out any there is none of.
    func fetch<T: Codable & Identifiable>(_ type: T.Type, ids: [T.ID], in zone: Zone) throws(DatabaseError) -> [T] where T.ID: Codable & Sendable {
        var values: [T] = []
        for id in ids {
            if let value: T = try fetch(type, id: id, in: zone) { values.append(value) }
        }
        return values
    }
}

extension Database.Context {
    /// The values the `@References` property at `keyPath` of the value with `holderID` in `zone` points at, as this
    /// context has them now, drafts included, in the order they were added, without fetching the holder:
    ///
    /// ```swift
    /// let books: [Book] = try context.fetch(\Author.$books, of: 1)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `Holder` has no placeholder to name the property by.
    public func fetch<Holder: Decodable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, References<T>>, of holderID: some Encodable, in zone: Zone = .default
    ) throws(DatabaseError) -> [T] where T.ID: Codable & Sendable {
        observing(try read(try keyPath.address(of: holderID, in: zone), of: T.self))
    }

    /// The values the `@References` property at `keyPath` of `holder` points at, as this context has them now, drafts
    /// included, in the order they were added, as `fetch(holder.$tags)` reads them:
    ///
    /// ```swift
    /// let tags: [Tag] = try context.fetch(\.tags, of: note)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `keyPath` names no `@References` property of `Holder`.
    public func fetch<Holder: Encodable & Identifiable & Sendable, T: Codable & Identifiable>(
        _ keyPath: KeyPath<Holder, [T]>, of holder: Holder
    ) throws(DatabaseError) -> [T] where Holder.ID: Encodable, T.ID: Codable & Sendable {
        observing(try read(try holder.address(at: keyPath), of: T.self))
    }

    /// A model's `note.tags` is always empty, since a model holds no references, only where they are.
    @available(*, unavailable, message: "A model holds no references. Fetch note.$tags, or fetch(\\.tags, of: note).")
    public func fetch<T: Identifiable>(_ values: [T]) -> [T] { values }

    /// The values `references` point at, as this context has them now, drafts included, in the order they were added,
    /// leaving out any deleted one: what a view holding them shows.
    ///
    /// ```swift
    /// let notes: [Note] = try context.fetch(folder.$notes)
    /// ```
    ///
    /// - Throws: `DatabaseError.schema` when `references` belong to no value's property, as a view's storage before it
    ///   is handed one.
    public func fetch<T: Codable & Identifiable>(_ references: References<T>) throws(DatabaseError) -> [T] where T.ID: Codable & Sendable {
        observing(try read(references.address, of: T.self))
    }
}
