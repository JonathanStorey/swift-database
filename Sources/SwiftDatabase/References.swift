public import Versioning

/// Read-only links to values of `Target`, in the order they were linked, each held by an ``AnyReference`` row rather
/// than inside the holder's JSON.
///
/// ```swift
/// struct Note: Codable, Hashable {
///     @References(Tag.self) var tags: [Reference<Tag>]
/// }
///
/// note.$tags.ids      // [Tag.ID], in the order they were linked
/// ```
///
/// It is empty until the database fills it. Like ``Reference``, it is never encoded, so it never reaches the holder's
/// JSON or a server, and it is empty whenever a value is decoded. The holder's schema records the property as
/// `{"x-references": "Tag"}`, naming the target's type.
@propertyWrapper
public struct References<Target: Identifiable>: Hashable, Sendable where Target.ID: Decodable {
    /// The references, in the order they were linked.
    public let wrappedValue: [Reference<Target>]

    /// No references to values of `target`.
    public init(_ target: Target.Type) {
        wrappedValue = []
    }

    /// `references`, in the order they were linked.
    init(_ references: [Reference<Target>]) {
        wrappedValue = references.sorted()
    }

    /// What these references point at.
    public var projectedValue: Reference<Target>.Destination {
        Reference<Target>.Destination(wrappedValue)
    }
}

extension References: Codable {
    /// Always empty, whatever the decoder holds.
    public init(from decoder: any Decoder) throws {
        self.init(Target.self)
    }

    /// Writes `null`. A keyed container leaves the property out instead.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}

/// A to-many relationship's schema names the target's type, such as `{"x-references": "Tag"}`.
extension References: JSONAnnotatable {
    public static var annotations: Set<JSONAnnotation> {
        [.keyword("references", values: [String(describing: Target.self)])]
    }
}

// Synthesized `Codable` calls these instead of the generic methods, so references are never read or written.
extension KeyedDecodingContainer {
    /// No references. The key is read as optional only so that recording a schema sees the property and its
    /// annotation, and nothing is read from it, so the references are empty whatever the key holds.
    public func decode<Target>(_ type: References<Target>.Type, forKey key: Key) throws -> References<Target> {
        _ = try decodeIfPresent(AnnotationOnly<References<Target>>.self, forKey: key)
        return References(Target.self)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Target>(_ value: References<Target>, forKey key: Key) throws {}
}
