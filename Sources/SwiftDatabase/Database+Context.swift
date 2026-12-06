public import Foundation
public import Observation
import Versioning

extension Database {
    /// Where the app edits values before saving them, as `ModelContext` is in SwiftData.
    ///
    /// Each change is a draft until `save()`, which writes every draft in one transaction, merged onto whatever was
    /// saved since the draft opened. Reads see the drafts first, then the database, so a view shows the edit as it is
    /// made. Background work keeps using the `Sendable` database itself.
    ///
    /// ```swift
    /// let context = try LocalDatabase.Context(database)
    /// var note = try context.fetch(Note.self, id: id) ?? Note(id: id)
    /// note.title = "Groceries"
    /// context.insert(note)
    /// try context.save()
    /// ```
    @MainActor @Observable
    public final class Context {
        /// The database this context reads from and saves into, as `ModelContext.container`.
        public let database: Database
        /// Each `@Reference` and `@References` property paired with its other side, keyed by path, such as
        /// `"Note.tags"`.
        let relationships: [String: (target: String, inverse: String?, kind: Relationship.Kind, deleteRule: Relationship.DeleteRule)]
        /// The draft of each value this context changed since it last saved or rolled back.
        var drafts: [Row.ID: Draft] = [:]

        /// A context on `database`.
        ///
        /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when a registered type's relationships do not pair, such as a
        ///   `from:` naming a property that does not point back.
        public init(_ database: Database) throws(Error) {
            relationships = try database.schemas.relationships()
            self.database = database
        }

        /// Opens or replaces the draft of `value` in `zone`, which `save()` writes as `Batch.insert` does.
        ///
        /// - Precondition: `value` encodes as a JSON object.
        public func insert<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) where T.ID: Codable & Sendable {
            draft(of: T.self, id: value.id, in: zone).ours = Row(value, zone: zone).json.flatMap(JSONRepresentation.init(data:))
        }

        /// Deletes the value of `type` with `id` from `zone`, and returns it as it was, or `nil` when there was none or
        /// `type` cannot read it.
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            let value: T? = try fetch(type, id: id, in: zone)
            draft(of: type, id: id, in: zone).ours = nil
            return value
        }

        /// Deletes `value` from `zone`, and returns it as it was, or `nil` when there was none.
        @discardableResult
        public func delete<T: Codable & Identifiable>(_ value: T, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            try delete(T.self, id: value.id, in: zone)
        }

        /// The draft of the value of `type` with `id` in `zone`, or else its saved value, decoded as `Database.fetch`
        /// decodes it, or `nil` when it was deleted, there is none, or `type` cannot read it.
        public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, in zone: Server.Zone) throws(Error) -> T? where T.ID: Codable & Sendable {
            let identifier = Row.ID(type: String(describing: type), id: id, zone: zone)
            guard let draft: Draft = drafts[identifier] else { return try database.fetch(type, id: id, in: zone) }
            guard let ours: JSONRepresentation = draft.ours else { return nil }
            return database.decode(type, from: Data(ours.description.utf8), id: identifier, userInfo: try database.linkInfo(for: identifier))
        }

        /// Whether `save()` has anything to write, as `ModelContext.hasChanges`.
        ///
        /// A draft put back as it was saved, such as a value inserted unchanged, is not a change.
        public var hasChanges: Bool {
            drafts.values.contains { $0.ours != $0.base }
        }

        /// Writes every changed draft in one transaction, then reads from the database again.
        ///
        /// Each value merges onto what was saved since its draft opened: ours wins where both changed a key, and a
        /// change to another key is kept. An edited value deleted since is saved again. When the save throws, nothing
        /// is written and every draft stays.
        public func save() throws(Error) {
            let changes: [Batch.Change] = drafts.compactMap { id, draft in
                guard draft.ours != draft.base else { return nil }
                return .editing(Row(id: id, json: draft.ours.map { Data($0.description.utf8) }, tag: nil), base: draft.base)
            }
            try database.apply(changes)
            drafts = [:]
        }

        /// Discards every draft, so reads show the saved values again, as `ModelContext.rollback()`.
        public func rollback() {
            drafts = [:]
        }

        /// The draft of the value of `type` with `id` in `zone`, opened from its saved value when there is none yet.
        ///
        /// The base is the saved value as `type` decodes and encodes it, so a value inserted unchanged equals it, or the
        /// saved JSON itself when `type` cannot read it, so deleting it is still a change. A read that fails opens the
        /// draft with no base, which saves ours merged onto whatever is saved then.
        private func draft<T: Codable & Identifiable>(of type: T.Type, id: T.ID, in zone: Server.Zone) -> Draft where T.ID: Codable & Sendable {
            let identifier = Row.ID(type: String(describing: type), id: id, zone: zone)
            if let draft: Draft = drafts[identifier] { return draft }
            let saved: Data? = (try? database.rows(where: "id = ?", [identifier.text]))?.first?.json
            let read: T? = saved.flatMap { database.decode(type, from: $0, id: identifier, userInfo: [:]) }
            let draft = Draft(base: read.flatMap { Row($0, zone: zone).json.flatMap(JSONRepresentation.init(data:)) } ?? saved.flatMap(JSONRepresentation.init(data:)))
            drafts[identifier] = draft
            return draft
        }
    }
}

extension Database.Context {
    /// One value's unsaved change: the value as the app changed it, and the saved value it started from.
    @Observable
    final class Draft {
        /// The value as the app changed it, or `nil` when deleted.
        var ours: JSONRepresentation?
        /// The saved value when the draft opened, or `nil` when there was none.
        var base: JSONRepresentation?

        /// A draft of `base`, unchanged.
        init(base: JSONRepresentation?) {
            self.ours = base
            self.base = base
        }
    }
}

extension Database.Context where Server.Zone: ExpressibleByNilLiteral {
    /// Opens or replaces the draft of `value` in the default zone.
    public func insert<T: Codable & Identifiable>(_ value: T) where T.ID: Codable & Sendable {
        insert(value, in: nil)
    }

    /// Deletes the value of `type` with `id` from the default zone, and returns it as it was.
    @discardableResult
    public func delete<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Database.Error) -> T? where T.ID: Codable & Sendable {
        try delete(type, id: id, in: nil)
    }

    /// Deletes `value` from the default zone, and returns it as it was.
    @discardableResult
    public func delete<T: Codable & Identifiable>(_ value: T) throws(Database.Error) -> T? where T.ID: Codable & Sendable {
        try delete(value, in: nil)
    }

    /// The draft or saved value of `type` with `id` in the default zone.
    public func fetch<T: Codable & Identifiable>(_ type: T.Type, id: T.ID) throws(Database.Error) -> T? where T.ID: Codable & Sendable {
        try fetch(type, id: id, in: nil)
    }
}
