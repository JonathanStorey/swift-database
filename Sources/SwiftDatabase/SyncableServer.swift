public import Foundation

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
    /// `types` names every type the database registered, such as `"Note"`, sorted, for a server that must ask for
    /// each type separately. A server that sends every type at once can ignore it.
    ///
    /// Hand each page to `batch` in order, with the token that covers everything up to and including that page.
    /// The database saves the page and its token together, so a fetch that stops partway resumes after the last
    /// page saved. A page may be empty, which still moves the token forward. Return once caught up, and throw
    /// when the server fails. Rethrow an error from `batch`, which means the page was not saved.
    func fetch(
        _ types: [String],
        since token: Token?,
        in storage: Database.Storage,
        batch: @Sendable ([Database.Change], Token) throws -> Void
    ) async throws

    /// Uploads `changes` in `storage`, every change there the server has not confirmed yet.
    ///
    /// Batch, order and retry them however the server needs. Hand each accepted batch to `batch`, with each
    /// change's new tag, or `nil` for a server without tags, so it is saved before the next one goes. Leave out a
    /// change the server rejected, such as one that conflicts: it stays pending, the next fetch merges the server's
    /// value, and the next sync sends it again. Throw when the server fails.
    func send(
        _ changes: [Database.Change],
        in storage: Database.Storage,
        batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void
    ) async throws
}
