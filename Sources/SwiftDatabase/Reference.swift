import Foundation
public import Versioning

/// A read-only link to one value of `Target`, held by an ``AnyReference`` row rather than inside its holder's JSON.
///
/// ```swift
/// struct Note: Codable, Hashable {
///     @Reference(Folder.self) var folder: Reference<Folder>?
///     @References(Tag.self) var tags: [Reference<Tag>]
/// }
///
/// note.folder?.id     // Folder.ID
/// note.tags.map(\.id) // [Tag.ID], in the order they were linked
/// ```
///
/// It is both the wrapper for a link to one value and each element of ``References``. The wrapper starts empty and
/// reads as `nil` until the database fills it, so an empty reference is never handed out.
///
/// It is never encoded, so it never reaches the holder's JSON or a server, and it is empty whenever a value is decoded.
/// The holder's schema records the property as `{"x-reference": "Folder"}`, naming the target's type, so the
/// database can confirm a relationship from the declarations on both sides. Equality and hashing compare the target's id, and sorting follows when each link was made.
@propertyWrapper
public struct Reference<Target: Identifiable>: Identifiable, Hashable, Comparable where Target.ID: Decodable {
    /// The link this reference reads and the index of the path holding it, or `nil` while the wrapper is empty.
    private let link: (reference: AnyReference, holder: Int)?

    /// An empty reference to a value of `target`.
    public init(_ target: Target.Type) {
        link = nil
    }

    /// The reference from `holder` along `reference`, to its other path.
    ///
    /// - Throws: `DecodingError` when `holder` is not one of the link's paths, or the other path's id is not a
    ///   `Target.ID`.
    init(_ reference: AnyReference, holder: AnyReference.Path) throws {
        guard reference.paths.count == 2, let index = reference.paths.firstIndex(of: holder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "\(holder.name) is not a path in this link."))
        }
        _ = try JSONDecoder().decode(Target.ID.self, from: Data(reference.paths[1 - index].id.utf8))
        link = (reference, index)
    }

    /// This reference, or `nil` while it is empty.
    public var wrappedValue: Self? {
        link == nil ? nil : self
    }

    /// What this reference points at.
    public var projectedValue: Destination {
        Destination(link == nil ? [] : [self])
    }

    /// The target's id.
    public var id: Target.ID {
        // Making the reference checked that this decodes, so it cannot fail.
        try! JSONDecoder().decode(Target.ID.self, from: Data(paths.to.id.utf8))
    }

    /// The side holding this reference, such as `"Note.tags"`.
    public var from: String { paths.from.name }

    /// The side the target holds, such as `"Tag.notes"`, as the link was written. A target that declares nothing back
    /// is named by its type alone, such as `"Tag"`.
    public var to: String { paths.to.name }

    /// The link this reference reads, so removing the reference deletes that row.
    var anyReference: AnyReference { filled.reference }

    /// The holder's path, then the target's.
    private var paths: (from: AnyReference.Path, to: AnyReference.Path) {
        let (reference, holder) = filled
        return (reference.paths[holder], reference.paths[1 - holder])
    }

    /// The link and the holder's index. Only a reference the database filled reaches this.
    private var filled: (reference: AnyReference, holder: Int) {
        guard let link else { preconditionFailure("An empty reference is never handed out.") }
        return link
    }
}

extension Reference {
    /// Compares the targets' ids.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.targetID == rhs.targetID
    }

    /// Hashes the target's id.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(targetID)
    }

    /// The order the links were made in, then the targets' ids.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.link?.reference.timestamp, rhs.link?.reference.timestamp) {
        case let (left?, right?) where left != right: left < right
        default: (lhs.targetID ?? "") < (rhs.targetID ?? "")
        }
    }

    /// The target's id as canonical JSON text, or `nil` while the wrapper is empty.
    private var targetID: String? {
        link.map { $0.reference.paths[1 - $0.holder].id }
    }
}

extension Reference {
    /// What a relationship property points at: the projected value of both wrappers.
    ///
    /// ```swift
    /// note.$tags.type   // Tag.self
    /// note.$tags.ids    // [Tag.ID], in the order they were linked
    /// note.$folder.ids  // [Folder.ID], with at most one
    /// ```
    ///
    /// It reads the links the property holds.
    public struct Destination: Hashable {
        /// The type pointed at.
        public var type: Target.Type { Target.self }
        /// The ids pointed at, in the order they were linked.
        public let ids: [Target.ID]

        /// What `references`, all held by one property, point at.
        init(_ references: [Reference<Target>]) {
            ids = references.map(\.id)
        }
    }
}

extension Reference: Sendable {}

extension Reference.Destination: Sendable where Target.ID: Sendable {}

extension Reference: Codable {
    /// Always empty, whatever the decoder holds.
    public init(from decoder: any Decoder) throws {
        link = nil
    }

    /// Writes `null`. A keyed container leaves the property out instead.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

/// A to-one relationship's schema names the target's type, such as `{"x-reference": "Folder"}`.
extension Reference: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        [.keyword("reference", values: [String(describing: Target.self)])]
    }
}

/// Reads nothing and records only `Wrapper`'s annotations, so recording a schema sees a relationship property without
/// decoding the wrapper itself. A decoded `Reference` is empty, and reading an empty reference's `id`, as recording an
/// `Identifiable` type does, stops the program.
struct AnnotationOnly<Wrapper: JSONAnnotatable>: Decodable, JSONAnnotatable {
    static var annotations: Set<JSONAnnotation> { Wrapper.annotations }

    init(from decoder: any Decoder) throws {}
}

// Synthesized `Codable` calls these instead of the generic methods, so a reference is never read or written.
extension KeyedDecodingContainer {
    /// An empty reference. Its key is read as optional only so that recording a schema sees the property and its
    /// annotation, and nothing is read from it, so the reference is empty whatever the key holds.
    public func decode<Target>(_ type: Reference<Target>.Type, forKey key: Key) throws -> Reference<Target> {
        _ = try decodeIfPresent(AnnotationOnly<Reference<Target>>.self, forKey: key)
        return Reference(Target.self)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Target>(_ value: Reference<Target>, forKey key: Key) throws {}
}
