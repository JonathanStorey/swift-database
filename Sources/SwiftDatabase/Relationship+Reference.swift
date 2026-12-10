import Foundation
import Versioning

extension Relationship {
    /// One reference between two values, stored as its own row.
    ///
    /// The source is the value whose property is answered, or answers nothing, such as a folder's `notes`, and the
    /// target is the value it points at, with the property answering it with `from:`, such as a note's `folder`. A
    /// target with no property is the target of a one-sided reference, which its type knows nothing of.
    ///
    /// ```json
    /// {"id": "…", "source": {"type": "Folder", "path": "notes", "id": "\"f1\""},
    ///  "target": {"type": "Note", "path": "folder", "id": "\"n1\""}, "timestamp": "…"}
    /// ```
    ///
    /// The id is the checksum of the source, then the target, so the same reference always makes the same row. A path's
    /// property is part of it, so a one-sided reference from `Note.tags` to `Tag` and a relationship from `Note.tags`
    /// to `Tag.notes` between the same two values are different rows. The timestamp is not part of it: it only orders
    /// references on a to-many side, so references are appended and never reordered. The kind of relationship is not
    /// stored: the schemas say it.
    ///
    /// A property that is its own other side, such as `Contact.friends`, is both source and target, so its reference
    /// puts the lesser id first, and references from either end are the same row.
    ///
    /// It is registered like any other type, so its schema and rows are named `Reference`, and both ends are
    /// `@Indexed` like any type's properties, so finding a value's references, from either end, reads only those. It is
    /// nested in ``Relationship`` so that its name does not clash with `Reference<Target>`, the value a property reads
    /// from it.
    struct Reference: Identifiable, Codable, Sendable {
        /// One value in a reference, and the property that holds it.
        struct Path: Codable, Hashable, Sendable {
            /// The value's type name, such as `"Note"`.
            let type: String
            /// The property holding the reference, such as `"tags"`, or `nil` when the type declares nothing for it.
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

            /// The path to the value of `type` whose id is the canonical JSON text `id`, as a stored end holds it.
            init(type: String, path: String?, stored id: String) {
                self.type = type
                self.path = path
                self.id = id
            }

            /// The side's name, such as `"Note.tags"`, or the type alone, such as `"Tag"`, when no property holds it.
            var name: String {
                path.map { "\(type).\($0)" } ?? type
            }
        }

        /// The checksum of the source, then the target.
        let id: UUID
        /// The value whose property is answered, or answers nothing.
        @Indexed private(set) var source: Path
        /// The value the source points at.
        @Indexed private(set) var target: Path
        /// When the reference was made, which orders it among the references on a to-many side.
        let timestamp: Timestamp

        /// The reference from `source` to `target`, made at `timestamp`. Two ends of one property are put in order of
        /// their ids.
        ///
        /// - Precondition: `source` and `target` differ, and `source` has a property.
        init(source: Path, target: Path, timestamp: Timestamp = Timestamp()) {
            precondition(source != target, "A reference joins two different paths.")
            precondition(source.path != nil, "A reference's source has a property.")
            self.init(unchecked: source, target: target, timestamp: timestamp)
        }

        /// The reference from `source` to `target`, as ``init(source:target:timestamp:)`` makes it, without its checks.
        private init(unchecked source: Path, target: Path, timestamp: Timestamp) {
            let isOneProperty: Bool = source.type == target.type && source.path == target.path
            let ends: [Path] = isOneProperty && target.id < source.id ? [target, source] : [source, target]
            self.source = ends[0]
            self.target = ends[1]
            self.timestamp = timestamp
            id = ends.checksum().uuid
        }
    }
}

extension Relationship.Reference {
    /// The reference a row of `references` holds, its columns from `source_type` to `timestamp` in order, an empty
    /// path for an end without a property, or `nil` when they cannot be read.
    init?(columns: [(any Sendable)?]) {
        let strings: [String] = columns.prefix(7).compactMap { $0 as? String }
        guard strings.count == 7, let uuid = UUID(uuidString: strings[6]), let timestamp = Timestamp(rawValue: uuid) else { return nil }
        let end: (Int) -> Path = { index in
            Path(type: strings[index], path: strings[index + 1].isEmpty ? nil : strings[index + 1], stored: strings[index + 2])
        }
        let source: Path = end(0), target: Path = end(3)
        guard source != target, source.path != nil else { return nil }
        self.init(source: source, target: target, timestamp: timestamp)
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
    /// The paths are not checked, since recording a schema decodes placeholders for both. Whoever reads a reference
    /// checks that it holds the value it reads from, as ``Reference`` does. Each is read through `@Indexed`, so the
    /// schema records its index.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _ = try container.decode(UUID.self, forKey: .id)
        self.init(unchecked: try container.decode(Indexed<Path>.self, forKey: .source).wrappedValue,
                  target: try container.decode(Indexed<Path>.self, forKey: .target).wrappedValue,
                  timestamp: try container.decode(Timestamp.self, forKey: .timestamp))
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, target, timestamp
    }
}

/// Two versions of one reference differ only in when it was made, since its id is the checksum of its ends, so a
/// conflict keeps the later one. Its timestamp is its place on a to-many side, so the place it was last given wins, as
/// when the app moves a reference by removing it and adding it again. A version only one side changed is that side's.
extension Relationship.Reference: Mergeable {
    func merging(with theirs: Self, from base: Self) -> Self {
        if theirs.timestamp == base.timestamp { return self }
        if timestamp == base.timestamp { return theirs }
        return merging(with: theirs)
    }

    func merging(with theirs: Self) -> Self {
        theirs.timestamp > timestamp ? theirs : self
    }
}

extension Dictionary where Key == [String], Value == [Relationship.Reference] {
    /// `references` sorted out by the value at each end, keyed by its type and its id's JSON text, such as
    /// `["Note", "\"n1\""]`, so a value read with many others decodes only its own references rather than scan them all.
    init(byEnd references: [Relationship.Reference]) {
        self.init()
        for reference in references {
            self[[reference.source.type, reference.source.id], default: []].append(reference)
            // A reference from a value to itself is listed once.
            if reference.target.type != reference.source.type || reference.target.id != reference.source.id {
                self[[reference.target.type, reference.target.id], default: []].append(reference)
            }
        }
    }
}
