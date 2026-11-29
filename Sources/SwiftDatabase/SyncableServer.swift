/// A server a `Database` syncs with, such as CloudKit or a REST API.
public protocol SyncableServer: Sendable {
    /// The server's bookmark for what it has already sent, such as a `Date` or a cursor.
    ///
    /// Only the server knows what it means. The database stores it encoded, once per store, inside that store's
    /// file, so it survives relaunch and resets when the store is removed.
    associatedtype Token: Codable & Sendable
}
