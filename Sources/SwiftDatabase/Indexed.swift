public import Versioning

/// A property the database keeps an index of, so a query that filters or sorts by it reads only the values it needs,
/// as `#Index` does in SwiftData.
///
/// ```swift
/// struct Note: Codable, Identifiable {
///     var id: UUID
///     @Indexed var title: String
///     @Indexed var modified: Date
/// }
///
/// @Records(sortBy: [SortDescriptor(\.modified, order: .reverse)], batchSize: 50) private var notes: [Note]
/// ```
///
/// The JSON stays exactly as the bare property writes it, and the schema gains `"x-index": true`, so adding or
/// removing the wrapper changes nothing stored or synced. The index is local: a server never sees it, since every
/// query runs in the database.
///
/// The database makes one index for each indexed property of each registered type as it opens, ordered by zone, then
/// by the property, and drops one whose property is no longer indexed. It serves:
/// - `==`, `<`, `<=`, `>`, `>=` and a range's `contains` on the property, written at the top of a predicate or joined
///   there by `&&`, such as `#Predicate { $0.modified > cutoff && !$0.isArchived }`. A `!=` or an `||` reads every
///   value of the type.
/// - a sort whose first descriptor is the property, which then reads values in order and stops at a `@Records`
///   batch's end rather than sorting every value. Text sorts by the comparator `SortDescriptor` uses unless told
///   otherwise, `.localizedStandard`, which Apple platforms index in the device's locale and Linux sorts in Swift.
///
/// It indexes a `String`, a number, a `Bool`, a `Date`, a `UUID` or an enum held by a stored property, one inside a
/// nested struct included, and a struct as a whole, which serves `==` on the whole struct. A `@Reference` or
/// `@References` property needs no index: the database's own reference rows declare both ends `@Indexed`, so a test
/// such as `$0.tags.contains { $0.id == tag }` reads every value holding `tag` at once. Each index makes every write of
/// its type a little slower, so index what a large list filters or sorts by, not everything.
///
/// - Important: `Database.init` throws `DatabaseError.schema` for an index on a list or a dictionary, which no index
///   can serve, and for one inside a list or a dictionary, which no index can reach.
@propertyWrapper
public struct Indexed<Value: Codable>: JSONAnnotatedWrapper {
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }

    /// `"x-index": true`, which `Database.init` reads.
    public static var annotations: Set<JSONAnnotation> { [.keyword("index")] }
}

extension Indexed: Sendable where Value: Sendable {}
extension Indexed: Equatable where Value: Equatable {}
extension Indexed: Hashable where Value: Hashable {}
