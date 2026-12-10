/// A group of values a server keeps, shares and removes together, named as CloudKit names a record zone.
///
/// Every call works in `.default` unless it names another zone, by a literal or by a name the user typed:
///
/// ```swift
/// context.insert(note, in: "Work")
/// @Records(in: "Work") private var notes: [Note]
/// let zone = Zone(name)   // traps on an invalid name: check `Zone.isValid(name)` first for input
/// ```
///
/// A name follows CloudKit's rules on every server, so a file can move to CloudKit keeping every zone: 1 to 255 ASCII
/// characters, not starting with `_`, which CloudKit reserves, as for its own `_defaultZone`. Names compare exactly,
/// as `String` does, so `"Work"` and `"work"` are two zones. A server whose service names zones another way maps
/// them in its own `encode(_:using:)`.
///
/// A zone has an `owner` only when another account shared it with the user. Only a server makes one, with
/// `Session.zone(named:owner:)`, so an app reads owners and never writes them.
public struct Zone: Hashable, Sendable {
    /// The zone's name, unique among its owner's zones.
    public let name: String
    /// The account that shared this zone with the user, as its server names accounts, or `nil` for the user's own,
    /// as CloudKit's `CKCurrentUserDefaultName`.
    public let owner: String?

    /// The zone named `name`, owned by the user.
    ///
    /// - Precondition: `name` is valid, as `isValid(_:)` checks.
    public init(_ name: String) {
        self.init(name, owner: nil)
    }

    /// The zone named `name`, owned by `owner`, as `Session.zone(named:owner:)` makes it.
    init(_ name: String, owner: String?) {
        precondition(Self.isValid(name), "\"\(name)\" is not a zone name: use 1 to 255 ASCII characters, not starting with \"_\".")
        self.name = name
        self.owner = owner
    }

    /// Where every value lives unless a call names another zone: an ordinary zone named `"Default"` on every server,
    /// never a service's own default, such as CloudKit's `_defaultZone`, which cannot be shared or synced by token.
    public static let `default`: Zone = Zone("Default")

    /// Whether `name` can name a zone: 1 to 255 ASCII characters, not starting with `_`.
    public static func isValid(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && name.utf8.allSatisfy { $0 < 128 } && !name.hasPrefix("_")
    }
}

extension Zone: ExpressibleByStringLiteral {
    /// The zone named by a literal, such as `"Work"`.
    ///
    /// - Precondition: the literal is valid, as `isValid(_:)` checks.
    public init(stringLiteral name: String) {
        self.init(name)
    }
}

/// A stored value holding a zone, such as an app's chosen zone kept with `@DataStorage`, registers: the schema
/// recorder reads it from `.default`, since the empty name it tries first is no zone, and a saved value missing it reads
/// `.default`.
extension Zone: JSONDefaultable {
    public static var defaultValue: Zone { .default }
}

extension Zone: CustomStringConvertible {
    public var description: String { owner.map { "\(name) (shared by \($0))" } ?? name }
}

extension Zone: Codable {
    /// Reads a bare name for the user's own zone, or `{"name": …, "owner": …}` for a shared one.
    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.singleValueContainer(), let name = try? container.decode(String.self) {
            guard Self.isValid(name) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "\"\(name)\" is not a zone name.")
            }
            self.init(name)
        } else {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let name: String = try container.decode(String.self, forKey: .name)
            guard Self.isValid(name) else {
                throw DecodingError.dataCorruptedError(forKey: .name, in: container, debugDescription: "\"\(name)\" is not a zone name.")
            }
            self.init(name, owner: try container.decodeIfPresent(String.self, forKey: .owner))
        }
    }

    /// Writes the user's own zone as its bare name, so the stored address of a value in `"Work"` is the same on every
    /// server, and a shared zone as `{"name": …, "owner": …}`.
    public func encode(to encoder: any Encoder) throws {
        if let owner {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(owner, forKey: .owner)
        } else {
            var container = encoder.singleValueContainer()
            try container.encode(name)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case name, owner
    }
}
