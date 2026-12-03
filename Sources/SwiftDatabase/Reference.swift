public import Versioning

/// A reference from the value holding it to a value of `Target`, stored as the target's own id.
///
/// ```swift
/// struct Note: Codable, Identifiable {
///     var id: UUID
///     @Reference(to: Folder.self) var folderID: Folder.ID?                 // cleared when the folder is removed
///     @Reference(to: Project.self, .deleteSelf) var projectID: Project.ID?  // removed with its project
///     @Reference(to: Album.self, .parent) var albumID: Album.ID?           // shared with its album in CloudKit
/// }
/// ```
///
/// The reference lives on the child and points at its parent, so a parent never lists its children. It is read-only
/// in Swift: a value built in code holds no reference, and only the database sets one, through a transaction's
/// `insert(_:into:at:)` and `remove(_:from:at:)`. Fetching a value reads the reference back.
///
/// It encodes the target's id alone, so the JSON holds `"folderID": "F1"`. Its schema names the target's type, as
/// `"x-reference": "Folder"`, and its action, so the database can keep every reference whole. A `nil` reference is
/// left out of a keyed container, and a missing key decodes as `nil`. Only a top-level property can hold a reference.
///
/// The projected value is the target's full address, its type, id and zone, such as to hand to a view. A reference
/// points into the zone of the value holding it, so the address is known once the value is fetched, and is `nil`
/// before then. Equality and hashing compare the id alone.
@propertyWrapper
public struct Reference<Target: Identifiable, Action: ReferenceAction>: Sendable, JSONAnnotatable where Target.ID: Codable & Sendable {
    /// The target's id, or `nil` when there is none.
    public let wrappedValue: Target.ID?
    /// The zone of the value this was fetched with, as `Row.ID` stores it, or `nil` when it was not fetched.
    let zone: JSONRepresentation?

    /// The target's address, or `nil` when there is no target or the value holding it was not fetched.
    public var projectedValue: ID? {
        guard let wrappedValue, let zone else { return nil }
        return ID(id: wrappedValue, zone: zone)
    }

    /// A reference to a `target` that is cleared when the target is removed.
    public init(to target: Target.Type) where Action == Nullify {
        self.init(id: nil, zone: nil)
    }

    /// A reference to a `target` that takes `action` when the target is removed.
    public init(to target: Target.Type, _ action: Action) {
        self.init(id: nil, zone: nil)
    }

    init(id: Target.ID?, zone: JSONRepresentation?) {
        wrappedValue = id
        self.zone = zone
    }

    public static var annotations: Set<JSONAnnotation> {
        Action.annotations.union([.keyword("reference", values: [String(describing: Target.self)])])
    }

    /// The address of the target.
    public typealias ID = ReferenceID<Target>
}

/// The type, id and zone of a value of `Target`, such as one a `Reference` points at, to hand to a view.
public struct ReferenceID<Target: Identifiable>: Hashable, Sendable where Target.ID: Codable & Sendable {
    /// The target's id.
    public let id: Target.ID
    /// The target's zone, as `Row.ID` stores it.
    let zone: JSONRepresentation
}

/// What happens to a value holding a `Reference` when the app removes its target.
public protocol ReferenceAction: Sendable {
    /// What the action adds to the reference's schema.
    static var annotations: Set<JSONAnnotation> { get }
}

/// The reference is cleared when its target is removed. The default.
public struct Nullify: ReferenceAction, Hashable {
    public init() {}
    public static var annotations: Set<JSONAnnotation> { [] }
}

/// The value holding the reference is removed with its target, as CloudKit's `.deleteSelf`.
public struct DeleteSelf: ReferenceAction, Hashable {
    public init() {}
    public static var annotations: Set<JSONAnnotation> { [.keyword("delete-self")] }
}

/// The target is the record's parent in CloudKit, which shares a record together with every record whose parent
/// points at it. Otherwise it acts as `.nullify`, as CloudKit's parent does: removing the target clears the reference.
///
/// A value has at most one parent, and a list cannot hold one, which the CloudKit encoder checks.
public struct Parent: ReferenceAction, Hashable {
    public init() {}
    public static var annotations: Set<JSONAnnotation> { [.keyword("parent")] }
}

extension ReferenceAction where Self == Parent {
    /// Makes the target the record's parent in CloudKit, and clears the reference when the target is removed.
    public static var parent: Parent { Parent() }
}

extension ReferenceAction where Self == Nullify {
    /// Clears the reference when its target is removed.
    public static var nullify: Nullify { Nullify() }
}

extension ReferenceAction where Self == DeleteSelf {
    /// Removes the value holding the reference with its target.
    public static var deleteSelf: DeleteSelf { DeleteSelf() }
}

extension Reference: Hashable {
    /// Compares the ids alone, so a fetched value equals the same value built in code.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.wrappedValue == rhs.wrappedValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(wrappedValue)
    }
}

extension Reference: Codable {
    /// The id the decoder holds, with the zone the database passes while fetching.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let id = container.decodeNil() ? nil : try container.decode(Target.ID.self)
        self.init(id: id, zone: decoder.userInfo[.zone] as? JSONRepresentation)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue {
            try container.encode(wrappedValue)
        } else {
            try container.encodeNil()
        }
    }
}

// Synthesized `Codable` calls these instead of the generic methods, so a `nil` reference behaves like an optional
// property: left out when encoding, and `nil` when its key is missing.
extension KeyedDecodingContainer {
    public func decode<Target, Action>(_ type: Reference<Target, Action>.Type, forKey key: Key) throws -> Reference<Target, Action> {
        if let reference = try decodeIfPresent(type, forKey: key) { return reference }
        return Reference(id: nil, zone: nil)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<Target, Action>(_ value: Reference<Target, Action>, forKey key: Key) throws {
        guard value.wrappedValue != nil else { return }
        try encodeIfPresent(Optional(value), forKey: key)
    }
}

extension CodingUserInfoKey {
    /// The zone of the value being fetched, as `Row.ID` stores it, which each `Reference` keeps.
    static let zone = CodingUserInfoKey(rawValue: "SwiftDatabase.zone")!
}
