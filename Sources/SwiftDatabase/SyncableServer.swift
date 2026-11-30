public import Foundation
public import Versioning

/// A server a `Database` syncs with, such as CloudKit or a REST API.
///
/// The protocol holds only what the database calls while it syncs. Anything else a server offers, such as deleting
/// a zone or sharing one, is a method on the server's own type.
///
/// A server that keeps JSON keeps the default `Entity`, `Database.Row`, and the default `encode` and `decode`,
/// which pass rows through unchanged.
public protocol SyncableServer: Sendable {
    /// What the server calls one value, including its zone.
    associatedtype Identifier: DatabaseIdentifier
    /// The server's bookmark for what it has already sent, such as a `Date` or a cursor per zone.
    ///
    /// Only the server knows what it means. The database stores it encoded, so it survives relaunch, and forgets it
    /// when everything is removed. `Never`, the default, means a server that never syncs, such as `Local`.
    associatedtype Token: Codable & Sendable = Never
    /// What the server sends and receives, such as a `CKRecord`.
    associatedtype Entity: Sendable = Database<Self>.Row
    /// Who is signed in, such as CloudKit's user record name. `Never` means a server without accounts.
    associatedtype Account: Hashable & Codable & Sendable = Never

    /// The account signed in on the server, or `nil` when signed out.
    ///
    /// The database asks before each sync. When the answer differs from the account last synced, it removes
    /// everything before fetching, since those values belong to the other account.
    var account: Account? { get async throws }

    /// Every zone on the server.
    ///
    /// The database asks at the start of each sync, after `account`, and again once it has sent. A zone in the last
    /// list but missing from the new one was removed on the server, so it is removed here too, along with any changes
    /// not sent yet. A zone never listed is never removed, so an empty list removes nothing.
    ///
    /// A server without zones keeps the default, `[.default]`. Any other server keeps the default, which is always
    /// empty, only when it learns of removed zones another way, such as from its fetch.
    var allZones: Set<Identifier.Zone> { get async throws }

    /// The entities that send `row`, with `json` set to `nil` for a removal and `tag` set to the last one the server
    /// gave.
    ///
    /// `reading` returns the stored JSON of another value, or `nil` when there is none, such as to follow a
    /// relationship. It only reads, and only during this call.
    func encode(_ row: Database<Self>.Row, schemas: [String: JSONSchema], reading: (Identifier) throws -> Data?) throws -> [Entity]

    /// The rows `entity` brings, each with `json` set to `nil` for a removal.
    ///
    /// It reads nothing else, so entities decode the same in any order. An entity that cannot be decoded is logged
    /// and skipped.
    func decode(_ entity: Entity, schemas: [String: JSONSchema]) throws -> [Database<Self>.Row]

    /// Fetches what changed since `token`, or everything when `token` is `nil`, and saves it into `page`.
    ///
    /// Save each page in order with the token that covers everything up to and including it. The database saves a
    /// page and its token together, so a fetch that stops partway resumes after the last page saved. A page may be
    /// empty, which still moves the token forward. Return once caught up, and throw when the server fails. Rethrow
    /// an error from `page`, which means the page was not saved.
    func fetch(since token: Token?, into page: Database<Self>.Page) async throws

    /// Uploads `entities`, every change the server has not confirmed yet.
    ///
    /// Batch, order and retry them however the server needs. Hand each batch the server saved to `batch`, as it now
    /// holds them, so each one is confirmed with its new tag before the next goes. Leave out an entity the server
    /// rejected, such as one that conflicts: its change stays pending, the next fetch merges the server's value, and
    /// the next sync sends it again. Throw when the server fails.
    func send(_ entities: [Entity], batch: @Sendable ([Entity]) throws -> Void) async throws
}

extension SyncableServer {
    /// The server's zone, the zone of its identifier.
    public typealias Zone = Identifier.Zone

    /// None listed, so a sync never removes a zone for missing from the list.
    public var allZones: Set<Zone> { [] }
}

extension SyncableServer where Identifier.Zone == DefaultZone {
    /// The only zone, which always exists.
    public var allZones: Set<DefaultZone> { [.default] }
}

extension SyncableServer where Account == Never {
    /// No accounts: always `nil`, so a sync never removes anything for an account change.
    public var account: Never? { nil }
}

extension SyncableServer where Entity == Database<Self>.Row {
    /// Sends the row as it is.
    public func encode(_ row: Database<Self>.Row, schemas: [String: JSONSchema], reading: (Identifier) throws -> Data?) throws -> [Entity] {
        [row]
    }

    /// Receives the row as it is.
    public func decode(_ entity: Entity, schemas: [String: JSONSchema]) throws -> [Database<Self>.Row] {
        [entity]
    }
}

extension SyncableServer where Token == Never {
    /// Nothing to fetch.
    public func fetch(since token: Never?, into page: Database<Self>.Page) async throws {}

    /// Nowhere to send.
    public func send(_ entities: [Entity], batch: @Sendable ([Entity]) throws -> Void) async throws {}
}

/// The server of a database that never syncs, with values grouped by optional zone names.
public struct Local: SyncableServer {
    public typealias Identifier = RecordID<String?>

    public init() {}
}

/// A database that never syncs.
public typealias LocalDatabase = Database<Local>
