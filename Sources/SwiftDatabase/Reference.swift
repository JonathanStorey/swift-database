import Foundation

/// A read-only link to one value of `Target`, held by an ``AnyReference`` row rather than inside its holder's JSON: the
/// element of a `@Relationship` property.
///
/// ```swift
/// note.folder?.id     // Folder.ID
/// note.tags.map(\.id) // [Tag.ID], in the order they were linked
/// ```
///
/// Only the database makes one. Equality and hashing compare the target's id, and sorting follows when each link was
/// made.
public struct Reference<Target: Identifiable>: Identifiable, Hashable, Comparable where Target.ID: Decodable {
    /// The link this reference reads and the index of the path holding it.
    private let link: (reference: AnyReference, holder: Int)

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
    var anyReference: AnyReference { link.reference }

    /// The holder's path, then the target's.
    private var paths: (from: AnyReference.Path, to: AnyReference.Path) {
        (link.reference.paths[link.holder], link.reference.paths[1 - link.holder])
    }
}

extension Reference {
    /// Compares the targets' ids.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.paths.to.id == rhs.paths.to.id
    }

    /// Hashes the target's id.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(paths.to.id)
    }

    /// The order the links were made in, then the targets' ids.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        let (left, right) = (lhs.link.reference.timestamp, rhs.link.reference.timestamp)
        return left != right ? left < right : lhs.paths.to.id < rhs.paths.to.id
    }
}

extension Reference {
    /// What a `@Relationship` property points at, as `$tags` or `$folder`.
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
