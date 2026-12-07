public import Versioning

/// A server a `Database` syncs with, such as CloudKit or a REST API.
///
/// The server owns how it syncs. When the database opens, it asks `schema(for:)` to describe each registered type.
/// It then calls `start(session:)` once, then `fetchChanges(into:)` and `sendChanges(from:)` for each sync, and each
/// works through the `Session` it is given, in whatever order the server needs. Anything else a server offers, such
/// as deleting a zone or sharing one, is a method on the server's own type.
public protocol SyncableServer: Sendable {
    /// What names a zone, a group of values the server keeps, shares and removes together, such as a CloudKit zone
    /// with its owner.
    ///
    /// `DefaultZone`, the default, means a server without zones. An optional zone, such as `String?`, has `nil` as
    /// its `defaultZone`, and any other zone, such as `String`, names its own. Each value's address is a `Snapshot.ID`:
    /// its type's name, its `Identifiable.id` and its zone.
    associatedtype Zone: Hashable & Codable & Sendable = DefaultZone
    /// The server's bookmark for what it has already fetched, such as a `Date` or a cursor.
    ///
    /// Only the server knows what it means. The database stores each one encoded under a key the server picks, such
    /// as one per zone or per database, so it survives relaunch, and deletes them all with `deleteAll()`. `Never`,
    /// the default, means a server that never syncs, such as `Local`.
    associatedtype Token: Codable & Sendable = Never
    /// How the server describes a registered type, such as a record layout it works out once.
    ///
    /// `JSONSchema`, the default, is the type's schema as the database records it.
    associatedtype Schema: Sendable = JSONSchema

    /// The side kept wherever a value the server sent and an unsent local change both changed a key differently.
    ///
    /// It applies to every type. A type or property that conforms to `Mergeable` settles its own conflicts first.
    /// `.ours`, the default, keeps the local change, which the next sync sends.
    var mergeStrategy: KeepMerge<JSONRepresentation> { get }

    /// The zone a call means when it names none, and where a new `Database.Context` starts, as
    /// `CKRecordZone.ID.default` is CloudKit's.
    ///
    /// `nil`, the default wherever `Zone` is `ExpressibleByNilLiteral`, as `DefaultZone` and every optional are.
    static var defaultZone: Zone { get }

    /// Describes `type` in the server's own terms, once for each registered type, as the database opens.
    ///
    /// The database keeps each schema while it is open and hands them to the server as `session.schemas`, keyed by
    /// type name. Throw to refuse a type the server can never sync, such as one whose name it cannot use, so the
    /// mistake fails `Database.init` rather than the type's first send.
    func schema(for type: any Codable.Type) throws -> Schema

    /// Starts the server, such as a sync engine that syncs on its own schedule, before anything else.
    ///
    /// The database calls it once, from `Database.start()` or the first `sync()`, and again after it throws. A
    /// server may keep `session` to save what arrives between syncs, and observe it to hear the app's own changes.
    func start(session: Database<Self>.Session) async throws

    /// Brings the server's changes here, such as its account, its zones and pages of rows.
    ///
    /// Save each page in one `session.transaction(_:)`, in order: `merge(snapshot:)` for each row, then `save(token:for:)`
    /// with the token that covers everything up to and including it, so a fetch that stops partway resumes after the
    /// last page saved. Throw when the server fails, and rethrow an error from `session`, which means nothing was
    /// saved.
    func fetchChanges(into session: Database<Self>.Session) async throws

    /// Uploads `session.pending()` and, in a `session.transaction(_:)`, calls `rebase(snapshot:)` with each row the server
    /// accepted, as it was sent, with the server's new tag.
    ///
    /// The database calls it after `fetchChanges(into:)`, so each pending row carries the server's latest tag.
    /// Batch, order and retry however the server needs. Leave out a row the server rejected, such as one that
    /// conflicts: it stays pending, the next fetch merges the server's value, and the next sync sends it again.
    func sendChanges(from session: Database<Self>.Session) async throws
}

extension SyncableServer {
    /// Each conflict keeps the local change.
    public var mergeStrategy: KeepMerge<JSONRepresentation> { .ours }

    /// Nothing to start: the server works only when the database syncs.
    public func start(session: Database<Self>.Session) async throws {}
}

extension SyncableServer where Zone: ExpressibleByNilLiteral {
    /// `nil`, which the database stores as an absent zone.
    public static var defaultZone: Zone { nil }
}

extension SyncableServer where Schema == JSONSchema {
    /// The type's schema as the database records it.
    public func schema(for type: any Codable.Type) throws -> JSONSchema {
        try JSONSchema(for: type)
    }
}

extension SyncableServer where Token == Never {
    /// Nothing to fetch.
    public func fetchChanges(into session: Database<Self>.Session) async throws {}

    /// Nowhere to send.
    public func sendChanges(from session: Database<Self>.Session) async throws {}
}

/// The server of a database that never syncs, with values grouped by optional zone names.
public struct Local: SyncableServer {
    public typealias Zone = String?

    public init() {}
}

/// A database that never syncs.
public typealias LocalDatabase = Database<Local>
