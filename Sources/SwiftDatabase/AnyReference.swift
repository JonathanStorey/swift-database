import Foundation
import Versioning

/// One link between two values, stored as its own row, that describes the relationship it belongs to.
///
/// Each path names a value and the property that holds the link, so a row says which relationship it is part of
/// without a declaration anywhere else. A path with no property is the far side of a one-sided pointer, a side its
/// type declares nothing for.
///
/// ```json
/// {"id": "…", "paths": [{"type": "Note", "path": "tags", "id": "\"n1\""}, {"type": "Tag", "path": "notes", "id": "7"}],
///  "relationship": "manyToMany", "timestamp": "…"}
/// ```
///
/// The id is the checksum of both paths, whatever their order, so the same link always makes the same row. A path's
/// property is part of it, so a pointer {`Note.tags`, `Tag`} and a relationship {`Note.tags`, `Tag.notes`} between
/// the same two values are different rows. The relationship and the timestamp are not part of it.
///
/// Paths are written in the order they were given, which is how a link keeps its direction: in a pointer, `paths[0]`
/// holds it, and in a `oneToMany`, `paths[0]` is the "one" side. The timestamp only orders links on a to-many side,
/// so links are appended and never reordered.
///
/// The database registers it under the reserved type name `AnyReference`.
struct AnyReference: Identifiable, Codable, Sendable {
    /// One value in a link, and the property that holds it.
    struct Path: Codable, Hashable, Sendable {
        /// The value's type name, such as `"Note"`.
        let type: String
        /// The property holding the link, such as `"tags"`, or `nil` when the type declares nothing for it.
        let path: String?
        /// The value's id as canonical JSON text, so a schema can record it and an index can match it exactly,
        /// whatever the key order of a composite id.
        let id: String

        /// The path to the value of `type` whose id is `id`, held by its property `path`.
        init(type: String, path: String?, id: JSONRepresentation) {
            self.type = type
            self.path = path
            self.id = id.text
        }

        /// The side's name, such as `"Note.tags"`, or the type alone, such as `"Tag"`, when no property holds it.
        var name: String {
            path.map { "\(type).\($0)" } ?? type
        }
    }

    /// The kind of relationship a link belongs to, from the properties on each side.
    ///
    /// It is `CaseIterable` so recording a schema can decode a real case.
    enum Relationship: String, Codable, CaseIterable, Sendable {
        /// `paths[0]` points at one value, and the far side declares nothing.
        case toOne
        /// `paths[0]` points at many values, and the far side declares nothing.
        case toMany
        /// Each side holds one value.
        case oneToOne
        /// `paths[0]` is the one value, whose property holds many, such as `Folder.notes`. `paths[1]` is one of the
        /// many, whose property holds one, such as `Note.folder`.
        case oneToMany
        /// Each side holds many values.
        case manyToMany
    }

    /// The type name the database keeps for links, which no registered type may use.
    static let typeName = "AnyReference"

    /// The checksum of both paths.
    let id: UUID
    /// Two paths, in the order they were given.
    let paths: [Path]
    /// The kind of relationship this link belongs to.
    let relationship: Relationship
    /// When the link was made, which orders it among the links on a to-many side.
    let timestamp: Timestamp

    /// The link from `first` to `second` in `relationship`, made at `timestamp`.
    ///
    /// - Precondition: `first` and `second` differ, and only the far side of a pointer has no property.
    init(_ first: Path, _ second: Path, relationship: Relationship, timestamp: Timestamp = Timestamp()) {
        precondition(first != second, "A link joins two different paths.")
        let isPointer: Bool = relationship == .toOne || relationship == .toMany
        precondition(first.path != nil && (second.path == nil) == isPointer, "Only the far side of a pointer has no property.")
        paths = [first, second]
        id = paths.ordered.checksum().uuid
        self.relationship = relationship
        self.timestamp = timestamp
    }
}

/// A link digests its paths in a fixed order, so either order of the same two paths makes the same checksum, which
/// is its id.
extension AnyReference: Digestible {
    func digest(into digester: inout Digester) {
        digester.combine(paths.ordered)
    }
}

/// A path digests its type, property and id. A missing property digests as null, so it never matches an empty one.
extension AnyReference.Path: Digestible {
    func digest(into digester: inout Digester) {
        digester.combine(type)
        digester.combine(path)
        digester.combine(id)
    }
}

extension AnyReference {
    /// Reads one or two different paths and derives the id from them, so the id always matches its paths. The stored
    /// id is read only so the schema declares it.
    ///
    /// One path reads too, since recording a schema decodes a single element of a list. Only a link with two paths
    /// joins anything, which whoever reads links checks.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _ = try container.decode(UUID.self, forKey: .id)
        let paths: [Path] = try container.decode([Path].self, forKey: .paths)
        guard (1...2).contains(paths.count), Set(paths).count == paths.count else {
            throw DecodingError.dataCorruptedError(forKey: .paths, in: container, debugDescription: "A link joins two different paths.")
        }
        self.paths = paths
        id = paths.ordered.checksum().uuid
        relationship = try container.decode(Relationship.self, forKey: .relationship)
        timestamp = try container.decode(Timestamp.self, forKey: .timestamp)
    }

    private enum CodingKeys: String, CodingKey {
        case id, paths, relationship, timestamp
    }
}

private extension [AnyReference.Path] {
    /// The paths sorted by type, then by property with a missing one last, then by id.
    var ordered: [AnyReference.Path] {
        sorted { ($0.type, $0.path == nil ? 1 : 0, $0.path ?? "", $0.id) < ($1.type, $1.path == nil ? 1 : 0, $1.path ?? "", $1.id) }
    }
}
