#if canImport(SwiftUI)
public import SwiftUI
#endif

extension RecordsContext {
    /// Changes what a `@Record` property, or a `@Referenced` one reading a ``Reference``, shows from `current` to
    /// `target`, in `zone`: an edit of the same value drafts it, and another value is drafted as it is, which a value
    /// already saved unchanged is not, and points `reference` at it. `nil` removes `reference`, and without one changes
    /// nothing, since a record never deletes the value it shows.
    func replace<T: Codable & Identifiable>(_ current: T?, with target: T?, through reference: Reference<T>?, zone: Zone?) throws(DatabaseError)
    where T.ID: Codable & Sendable {
        if let target, target.id == current?.id {
            try insert(target, zone: zone)
        } else if let reference {
            try apply(target.difference(from: current) { $0.id == $1.id }, to: reference.references)
        } else if let target {
            try insert(target, zone: zone)
        }
    }
}

#if canImport(SwiftUI)
/// One value as a view shows and edits it, drafts included: the value with an id, or the target of a ``Reference``.
///
/// ```swift
/// struct AlbumDetail: View {
///     @Record private var album: Album?
///     @Record private var artist: Artist?
///
///     init(album: Album) {
///         _album = Record(album)              // follows the album by its id
///         _artist = Record(album.artist)      // the album's `@Reference var artist: Reference<Artist>`
///     }
///
///     var body: some View {
///         if let album {
///             TextField("Title", text: Binding($album)!.title)
///             Picker("Artist", selection: $artist) { … }
///         }
///     }
/// }
/// ```
///
/// The value is get-only, as `@Records`' values are: every change goes through `$`, a `Binding` to the value or `nil`.
/// Setting an edit of the same value drafts it. Setting a value with another id drafts it as it is, which a value
/// already saved unchanged is not, and then the property shows it: one read by id follows the new id, and one read
/// through a reference points the reference at it. Setting `nil` removes a reference, and otherwise changes nothing,
/// since a record never deletes the value it shows. Delete it with the context, as `Context.delete(_:in:)` does.
///
/// A value read by id is in the zone `in:` names, else the one the nearest `databaseZone(_:)` set, else
/// `Zone.default`, and it shows once it is inserted, by this view or anywhere else. A reference's target is in the
/// zone of the value the reference belongs to, as `@Referenced` reads it. Without a `database` modifier there is no
/// value and changes go nowhere.
@MainActor @propertyWrapper
public struct Record<Value: Codable & Identifiable>: DynamicProperty where Value.ID: Codable & Sendable {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    @Environment(\.databaseZone) private var environmentZone: Zone
    /// What the property read last, kept as long as the view.
    @State private var last = LastRead<Value>()
    /// The id `$` set in place of `id`, kept as long as the view, and followed until an `init` gives another `id`.
    @State private var moved: (from: Value.ID?, to: Value.ID)? = nil
    /// The id of the value shown, or `nil` for none, unless `reference` is given.
    private let id: Value.ID?
    /// The reference whose target is shown, in place of `id`.
    private let reference: Reference<Value>?
    /// The zone `in:` named, or `nil` for the environment's `databaseZone`.
    private let zone: Zone?

    /// The value, or `nil` when there is none, observing it.
    public var wrappedValue: Value? {
        read(observingValue: true).observed.values.first
    }

    /// A binding to the value or `nil`, which drafts an edit, shows another value, or removes a reference, as the
    /// type describes.
    public var projectedValue: Binding<Value?> {
        let (observed, zone) = read(observingValue: false)
        let context: (any RecordsContext)? = context
        let reference: Reference<Value>? = reference
        let id: Value.ID? = id
        let moved: State<(from: Value.ID?, to: Value.ID)?> = _moved
        return Binding(get: { @MainActor in
            observed.values.first.map { context?.current($0, stamp: observed.stamps[0], zone: zone) ?? $0 }
        }, set: { @MainActor (target: Value?) in
            let current: Value? = observed.values.first
            do throws(DatabaseError) {
                try context?.replace(current, with: target, through: reference, zone: zone)
                if reference == nil, let target, target.id != current?.id { moved.wrappedValue = (id, target.id) }
            } catch {
                context?.log(error, "@Record could not set \(Value.self)")
            }
        })
    }

    /// The value `value` is now, found by its id in the environment's `databaseZone`, or none for `nil`.
    public init(_ value: Value?) {
        id = value?.id
        reference = nil
        zone = nil
    }

    /// The value `value` is now, found by its id in `zone`, whatever the environment's `databaseZone`.
    public init(_ value: Value?, in zone: Zone) {
        id = value?.id
        reference = nil
        self.zone = zone
    }

    /// The value of `type` with `id` in the environment's `databaseZone`, or none for `nil`, as a view handed only an
    /// id, such as a navigation destination, reads it.
    public init(_ type: Value.Type, id: Value.ID?) {
        self.id = id
        reference = nil
        zone = nil
    }

    /// The value of `type` with `id` in `zone`, whatever the environment's `databaseZone`.
    public init(_ type: Value.Type, id: Value.ID?, in zone: Zone) {
        self.id = id
        reference = nil
        self.zone = zone
    }

    /// The value `reference` points at, or `nil`, as a `@Reference` property gives it, such as `album.artist`, or as an
    /// element of a `@References` list.
    public init(_ reference: Reference<Value>) {
        id = nil
        self.reference = reference
        zone = nil
    }

    /// The value as `LastRead` keeps it, and the zone it is in, or none without a context.
    private func read(observingValue: Bool) -> (observed: Observed<Value>, zone: Zone?) {
        guard let context else { return (Observed(), nil) }
        do throws(DatabaseError) {
            if let reference {
                let zone: Zone = try context.zone(of: reference.references)
                let key: AnyHashable = [AnyHashable(reference.references), AnyHashable(reference.id)]
                return (try last.read(from: context, for: key, zone: zone, observingValues: observingValue) { (context) throws(DatabaseError) in
                    try context.fetch(reference)
                }, zone)
            }
            let zone: Zone = zone ?? environmentZone
            // The id `$` moved to, while `init` still gives the id it moved from.
            let followed: Value.ID? = moved.flatMap { $0.from == id ? $0.to : nil } ?? id
            guard let followed else { return (Observed(), zone) }
            let key: AnyHashable = [AnyHashable(followed), AnyHashable(zone)]
            return (try last.read(from: context, for: key, zone: zone, observingValues: observingValue) { (context) throws(DatabaseError) in
                try context.observe(Value.self, id: followed, zone: zone)
            }, zone)
        } catch {
            context.log(error, "@Record could not fetch \(Value.self)")
            return (Observed(), nil)
        }
    }
}
#endif
