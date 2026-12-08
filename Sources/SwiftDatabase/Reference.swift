import Versioning

/// The read-only reference of a `@Reference` property: one value of `Target`, or none, with what it takes to read and
/// change the same property again on its own, as ``References`` has for many.
///
/// ```swift
/// note.folder.id                   // Folder.ID?, nil when the note is in no folder
/// note.folder == nil               // whether it is in none
/// try context.fetch(note.folder)   // Folder?, as the context has it now
/// NoteFolder(folder: note.folder)  // a view with `@Referenced` needs nothing else
/// ```
///
/// `nil` is the empty reference, as `Optional` uses it, so a property holding none compares equal to `nil`. Two places
/// keep their own `nil`: through optional chaining, `fetch(Note.self, id: id)?.folder == nil` asks whether the note is
/// missing, so ask `?.folder.isEmpty == true`, and in a `Predicate`, whose `nil` is always an `Optional`, test
/// `$0.folder.isEmpty` or `$0.folder.id == nil`.
///
/// It reads the newest of its property's references, so when two devices each set it, the later one shows until the
/// database deletes the other. Equality and hashing compare the target's id alone.
public struct Reference<Target: Identifiable>: Hashable, ExpressibleByNilLiteral where Target.ID: Decodable {
    /// The property's references, held by the value they belong to, of which the newest is this one's target.
    let references: References<Target>

    /// The reference `references` holds last, which is its newest.
    init(_ references: References<Target>) {
        self.references = references
    }

    /// The empty reference, read from no property.
    public init(nilLiteral: ()) {
        references = References()
    }

    /// The target's id, or `nil` when there is none.
    public var id: Target.ID? { references.last }

    /// Whether there is no target.
    public var isEmpty: Bool { references.isEmpty }
}

extension Reference {
    /// Compares the targets' ids.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
    }

    /// Hashes the target's id.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension Reference: Sendable where Target.ID: Sendable {}

extension Reference: Encodable where Target.ID: Encodable {
    /// Writes the target's id, or `null`, so a key path to a `@Reference` property finds the id its placeholder holds,
    /// and a predicate on `note.folder.id` reads as a filter on `$._folder`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}
