public import Foundation
public import Versioning

/// A server a `Database` syncs with, such as CloudKit or a REST API.
///
/// The app never calls a server directly. It calls `Database.sync(in:)`, and the database calls the server with the
/// right token for each store. Both calls carry `schemas`, each registered type's `JSONSchema` keyed by type name,
/// such as `"Note"`, so a server can shape its own records, or query one type at a time.
public protocol SyncableServer: Sendable {
    /// The server's bookmark for what it has already sent, such as a `Date` or a cursor.
    ///
    /// Only the server knows what it means. The database stores it encoded, once per store, inside that store's
    /// file, so it survives relaunch and resets when the store is removed.
    associatedtype Token: Codable & Sendable

    /// Fetches what changed in `storage` since `token`, or everything when `token` is `nil`.
    ///
    /// Each sync calls this first with `storage` set to `nil`, for every store at once, then once for each store.
    /// Do the work in whichever call fits the server and return at once from the other: a server with no stores, or
    /// one that fetches every store together, handles `nil` and names each change's store itself, and a server with
    /// a feed per store handles each named store. Each call has its own token.
    ///
    /// Hand each page to `batch` in order, with the token that covers everything up to and including that page.
    /// The database saves the page and its token together, so a fetch that stops partway resumes after the last
    /// page saved. A page may be empty, which still moves the token forward. Return once caught up, and throw
    /// when the server fails. Rethrow an error from `batch`, which means the page was not saved.
    func fetch(
        since token: Token?,
        in storage: Database.Storage?,
        schemas: [String: JSONSchema],
        batch: @Sendable ([Database.Change], Token) throws -> Void
    ) async throws

    /// The account signed in on the server, such as CloudKit's user record name, or `nil` when signed out.
    ///
    /// The database asks before each sync. When the answer differs from the account last synced, it removes every
    /// store before fetching, since those values belong to the other account. A server without accounts keeps the
    /// default, which is always `nil`.
    func account() async throws -> String?

    /// Every store the server has, such as one per zone, or `nil` when it has no stores of its own.
    ///
    /// The database asks before each sync, after `account()`. A store that synced before but is missing from the
    /// list was removed on the server, so it is removed here too, along with any changes not sent yet. A listed store
    /// the app has never seen is fetched by a sync of every store. A store that never synced is kept and sent, so
    /// the server creates it. `.default` is never removed. A server without stores keeps the default, which is
    /// always `nil`.
    func stores() async throws -> Set<Database.Storage>?

    /// Uploads `changes` in `storage`, every change there the server has not confirmed yet.
    ///
    /// Batch, order and retry them however the server needs. Hand each accepted batch to `batch`, with each
    /// change's new tag, or `nil` for a server without tags, so it is saved before the next one goes. Leave out a
    /// change the server rejected, such as one that conflicts: it stays pending, the next fetch merges the server's
    /// value, and the next sync sends it again. Throw when the server fails.
    func send(
        _ changes: [Database.Change],
        in storage: Database.Storage,
        schemas: [String: JSONSchema],
        batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void
    ) async throws
}

extension SyncableServer {
    /// No accounts: always `nil`, so a sync never removes anything for an account change.
    public func account() async throws -> String? { nil }

    /// No stores of its own: always `nil`, so a sync never adds or removes a store for it.
    public func stores() async throws -> Set<Database.Storage>? { nil }
}
