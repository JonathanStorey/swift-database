/// A server a `Database` syncs with, such as CloudKit or a REST API.
///
/// The app never calls a server directly. It calls `Database.sync(in:)`, and the database calls the server with the
/// right token for each store.
public protocol SyncableServer: Sendable {
    /// The server's bookmark for what it has already sent, such as a `Date` or a cursor.
    ///
    /// Only the server knows what it means. The database stores it encoded, once per store, inside that store's
    /// file, so it survives relaunch and resets when the store is removed.
    associatedtype Token: Codable & Sendable

    /// Fetches what changed in `storage` since `token`, or everything when `token` is `nil`.
    ///
    /// Hand each page to `changes` in order, with the token that covers everything up to and including that page.
    /// The database saves the page and its token together, so a fetch that stops partway resumes after the last
    /// page saved. A page may be empty, which still moves the token forward. Return once caught up, and throw
    /// when the server fails. Rethrow an error from `changes`, which means the page was not saved.
    func fetch(
        since token: Token?,
        in storage: Database.Storage,
        changes: @Sendable ([Database.Change], Token) throws -> Void
    ) async throws
}
