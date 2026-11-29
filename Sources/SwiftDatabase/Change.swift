public import Foundation
import Versioning

extension Database {
    /// One insertion or removal, saved by the app or a sync engine, or handed to a sync engine to send.
    ///
    /// A sync engine hands back the change it was given, with the server's new `tag` set on its row,
    /// once the server accepts it.
    public enum Change: Sendable, Hashable {
        /// Adds a value, or replaces the one with the same ID.
        case insert(Row)
        /// Removes a value. Only the row's ID, source and tag matter.
        case remove(Row)
    }
}

extension Database.Change {
    /// The row this change inserts or removes.
    var row: Database.Row {
        switch self {
        case .insert(let row), .remove(let row): row
        }
    }

    /// Inserts `value` from the app into `store`.
    ///
    /// - Precondition: `value` encodes as a JSON object whose `"id"` is a string or a number.
    public static func insert<T: Codable & Identifiable>(_ value: T, store: Database.Storage = .default) -> Self {
        .insert(Database.Row(value, store: store))
    }

    /// Removes `value` from the app out of `store`.
    ///
    /// - Precondition: `value` encodes as a JSON object whose `"id"` is a string or a number.
    public static func remove<T: Codable & Identifiable>(_ value: T, store: Database.Storage = .default) -> Self {
        .remove(Database.Row(id: Database.Row(value, store: store).id, json: nil, tag: nil))
    }

    /// Removes the value of `type` with `id` from the app out of `store`.
    ///
    /// - Precondition: `id` encodes as a JSON string or number.
    public static func remove<T: Codable & Identifiable>(_ type: T.Type, id: T.ID, store: Database.Storage = .default) -> Self
    where T.ID: Encodable {
        guard let data = try? JSONEncoder().encode(id), let key = JSONRepresentation(data: data)?.key else {
            preconditionFailure("\(T.self)'s id does not encode as a string or number")
        }
        return .remove(Database.Row(id: .init(type: String(describing: T.self), key: key, store: store), json: nil, tag: nil))
    }

    /// Inserts `json` from the server, saved with `save(server:)`, as the value with `key` of `type` in `store`, with the server's `tag`.
    ///
    /// It merges with any unsynced local changes. Nothing is checked here: the database logs JSON it cannot read,
    /// or whose `"id"` disagrees with `key`, and stores it anyway.
    public static func insert(type: String, key: String, store: Database.Storage = .default, json: Data, tag: Data?) -> Self {
        .insert(Database.Row(id: .init(type: type, key: key, store: store), json: json, tag: tag))
    }

    /// Removes the value with `key` of `type` in `store` because the server deleted it, saved with `save(server:)`.
    public static func remove(type: String, key: String, store: Database.Storage = .default) -> Self {
        .remove(Database.Row(id: .init(type: type, key: key, store: store), json: nil, tag: nil))
    }
}
