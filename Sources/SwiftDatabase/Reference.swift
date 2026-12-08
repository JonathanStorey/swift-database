import Versioning

/// One reference of a `@Reference` or `@References` property: the target it points at, or none, with what it takes to
/// read and change the same property again on its own, as ``References`` has for the whole list.
///
/// ```swift
/// note.folder.id                   // Folder.ID?, nil when the note is in no folder
/// note.folder == nil               // whether it is in none
/// try context.fetch(note.folder)   // Folder?, as the context has it now
/// NoteFolder(folder: note.folder)  // a view with `@Referenced` needs nothing else
///
/// ForEach(note.tags) { tag in TagRow(tag: tag) }   // each element of a list is one too
/// ```
///
/// A `@Reference` property reads the newest of its references, so when two devices each set it, the later one shows
/// until the database deletes the other. An element of a `@References` list points at its own target, which a view
/// given it reads and edits until the list no longer holds it.
///
/// `nil` is the empty reference, as `Optional` uses it, so a property holding none compares equal to `nil`. Two places
/// keep their own `nil`: through optional chaining, `fetch(Note.self, id: id)?.folder == nil` asks whether the note is
/// missing, so ask `?.folder.isEmpty == true`, and in a `Predicate`, whose `nil` is always an `Optional`, test
/// `$0.folder.isEmpty` or `$0.folder.id == nil`.
///
/// Equality and hashing compare the target's id alone, which is also its identity, so a list's elements work in
/// `ForEach` as they are.
public struct Reference<Target: Identifiable>: Hashable, Identifiable, ExpressibleByNilLiteral where Target.ID: Decodable {
    /// The references of the property this one was read from, held by the value they belong to.
    let references: References<Target>
    /// The target's id, or `nil` when there is none.
    public let id: Target.ID?

    /// The reference to `id` among `references`, the property it was read from.
    init(_ references: References<Target>, id: Target.ID?) {
        self.references = references
        self.id = id
    }

    /// The newest of `references`, as a `@Reference` property reads it.
    init(_ references: References<Target>) {
        self.init(references, id: references.ids.last)
    }

    /// The empty reference, read from no property.
    public init(nilLiteral: ()) {
        self.init(References(), id: nil)
    }

    /// Whether there is no target.
    public var isEmpty: Bool { id == nil }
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
