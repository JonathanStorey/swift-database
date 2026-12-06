import Foundation
import Versioning

extension Relationship {
    /// One link between two values, stored as its own row.
    ///
    /// The source is the value whose property declares the relationship, such as a folder's `notes`, or holds the
    /// reference, and the target is the value it points at, with the property answering it, such as a note's `folder`.
    /// A target with no property is the far side of a `@Reference` or `@References`, which its type declares nothing
    /// for.
    ///
    /// ```json
    /// {"id": "…", "source": {"type": "Folder", "path": "notes", "id": "\"f1\""},
    ///  "target": {"type": "Note", "path": "folder", "id": "\"n1\""}, "timestamp": "…"}
    /// ```
    ///
    /// The id is the checksum of the source, then the target, so the same link always makes the same row. A path's
    /// property is part of it, so a pointer from `Note.tags` to `Tag` and a relationship from `Note.tags` to
    /// `Tag.notes` between the same two values are different rows. The timestamp is not part of it: it only orders
    /// links on a to-many side, so links are appended and never reordered. The kind of relationship is not stored: the
    /// schemas say it.
    ///
    /// A property that is its own other side, such as `Contact.friends`, is both source and target, so its link puts
    /// the lesser id first, and links from either end are the same row.
    ///
    /// The database registers it like any other type, so its schema and rows are named `Reference`. It is nested in
    /// ``Relationship`` so that its name does not clash with `Reference<Target>`, the value a property reads from it.
    struct Reference: Identifiable, Codable, Sendable {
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

        /// The checksum of the source, then the target.
        let id: UUID
        /// The value declaring the relationship or holding the reference.
        let source: Path
        /// The value the source points at.
        let target: Path
        /// When the link was made, which orders it among the links on a to-many side.
        let timestamp: Timestamp

        /// The link from `source` to `target`, made at `timestamp`. Two ends of one property are put in order of their
        /// ids.
        ///
        /// - Precondition: `source` and `target` differ, and `source` has a property.
        init(source: Path, target: Path, timestamp: Timestamp = Timestamp()) {
            precondition(source != target, "A link joins two different paths.")
            precondition(source.path != nil, "A link's source has a property.")
            self.init(unchecked: source, target: target, timestamp: timestamp)
        }

        /// The link from `source` to `target`, as ``init(source:target:timestamp:)`` makes it, without its checks.
        private init(unchecked source: Path, target: Path, timestamp: Timestamp) {
            let isOneProperty: Bool = source.type == target.type && source.path == target.path
            (self.source, self.target) = isOneProperty && target.id < source.id ? (target, source) : (source, target)
            self.timestamp = timestamp
            id = [self.source, self.target].checksum().uuid
        }
    }
}

/// A path digests its type, property and id. A missing property digests as null, so it never matches an empty one.
extension Relationship.Reference.Path: Digestible {
    func digest(into digester: inout Digester) {
        digester.combine(type)
        digester.combine(path)
        digester.combine(id)
    }
}

extension Relationship.Reference {
    /// Reads the source and target and derives the id from them, so the id always matches its paths. The stored id is
    /// read only so the schema declares it.
    ///
    /// The paths are not checked, since recording a schema decodes placeholders for both. Whoever reads a link checks
    /// that it holds the value it reads from, as ``Reference`` does.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _ = try container.decode(UUID.self, forKey: .id)
        self.init(unchecked: try container.decode(Path.self, forKey: .source), target: try container.decode(Path.self, forKey: .target),
                  timestamp: try container.decode(Timestamp.self, forKey: .timestamp))
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, target, timestamp
    }
}
