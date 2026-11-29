public import Foundation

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
    /// Inserts `value` from the app into `partition`, or the default partition when `nil`.
    ///
    /// - Precondition: `value` encodes as a JSON object whose `"id"` is a string or a number.
    public static func insert<T: Codable & Identifiable>(_ value: T, in partition: String? = nil) -> Self {
        .insert(Database.Row(value, in: partition))
    }

    /// Removes `value` from the app out of `partition`, or the default partition when `nil`.
    ///
    /// - Precondition: `value` encodes as a JSON object whose `"id"` is a string or a number.
    public static func remove<T: Codable & Identifiable>(_ value: T, in partition: String? = nil) -> Self {
        .remove(Database.Row(id: Database.Row(value, in: partition).id, json: nil, tag: nil, revert: nil, isFetched: false))
    }

    /// Inserts `json` from the server as the value with `key` of `type` in `partition`, with the server's `tag`.
    ///
    /// It merges with any unsynced local changes. Nothing is checked here: the database logs JSON it cannot read,
    /// or whose `"id"` disagrees with `key`, and stores it anyway.
    public static func insert(type: String, key: String, in partition: String? = nil, json: Data, tag: Data?) -> Self {
        .insert(Database.Row(id: .init(type: type, key: key, in: partition), json: json, tag: tag, revert: nil, isFetched: true))
    }

    /// Removes the value with `key` of `type` in `partition` because the server deleted it.
    public static func remove(type: String, key: String, in partition: String? = nil) -> Self {
        .remove(Database.Row(id: .init(type: type, key: key, in: partition), json: nil, tag: nil, revert: nil, isFetched: true))
    }
}
