public import Versioning

/// A server a `Database` syncs with, such as CloudKit or a REST API.
///
/// The server owns how it syncs. When the database opens, it asks `schema(for:)` to describe each registered type.
/// It then calls `start(session:)` once, then `fetchChanges(into:)` and `sendChanges(from:)` for each sync, and each
/// works through the `Session` it is given, in whatever order the server needs. Both turn snapshots into what the
/// server keeps with `encode(_:using:)`, and back with `decode(_:using:)`, so `validate(roundTripsIn:)` can check the
/// trip without the server. Anything else a server offers, such as deleting a zone or sharing one, is a method on the
/// server's own type.
public protocol SyncableServer: Sendable {
    /// What names a zone, a group of values the server keeps, shares and removes together, such as a CloudKit zone
    /// with its owner.
    ///
    /// `DefaultZone`, the default, means a server without zones. Any other zone, such as `String` or a server's own
    /// zone type, names its `defaultZone`. Each value's address is a `Snapshot.ID`: its type's name, its
    /// `Identifiable.id` and its zone.
    associatedtype Zone: Hashable & Codable & Sendable = DefaultZone
    /// The server's bookmark for what it has already fetched, such as a `Date` or a cursor.
    ///
    /// Only the server knows what it means. The database stores each one encoded under a key the server picks, such
    /// as one per zone or per database, so it survives relaunch, and deletes them all with `deleteAll()`. `Never`,
    /// the default, means a server that never syncs, such as `Local`.
    associatedtype Token: Codable & Sendable = Never
    /// Why the server refused a value until the app changes it, such as a record too large, as `Result` names its
    /// error `Failure`.
    ///
    /// The server saves one with `save(failure:for:)`, the database stores it encoded in the value's row until any
    /// other write to the row, such as the app saving the value again, and the app reads it with
    /// `Context.failure(of:)`, and may throw it. `Never`, the default, means a server that refuses nothing, such as
    /// `Local`.
    associatedtype Failure: Error & Codable & Hashable = Never
    /// What the server knows of one value's last synced version, such as a CloudKit record's system fields, an eTag,
    /// or when the value last synced, as a type of the server's own.
    ///
    /// The server hands one back with each value it fetches or accepts, the database stores it encoded in the value's
    /// row and hands it back with each pending snapshot, so the next upload says which version it changes. The app
    /// reads it with `Context.tag(of:)`, such as to show when a value last synced. `Never`, the default, means a server
    /// that keeps none, such as `Local`.
    associatedtype Tag: Codable & Hashable & Sendable = Never
    /// How the server describes a registered type, such as a record layout it works out once.
    ///
    /// `JSONSchema`, the default, is the type's schema as the database records it.
    associatedtype Schema: Sendable = JSONSchema
    /// What the server keeps for snapshots, such as a `CKRecord`, exactly as it keeps it.
    ///
    /// `Snapshot`, the default, means a server that keeps each snapshot as it is, as `Collection` defaults its
    /// `SubSequence` to `Slice<Self>`.
    associatedtype Entity: Sendable = Database<Self>.Snapshot

    /// The side kept wherever a value the server sent and an unsent local change both changed a key differently.
    ///
    /// It applies to every type. A type or property that conforms to `Mergeable` settles its own conflicts first.
    /// `.ours`, the default, keeps the local change, which the next sync sends.
    var mergeStrategy: KeepMerge<JSONRepresentation> { get }

    /// The zone every call means when it names none, from `Database.fetch` to `@Records`, as
    /// `CKRecordZone.ID.default` is CloudKit's.
    ///
    /// `DefaultZone.default` for a server without zones. Any other server names its own, as `Local` does:
    ///
    /// ```swift
    /// static let defaultZone: String = "Default"
    /// ```
    static var defaultZone: Zone { get }

    /// Describes `type` in the server's own terms, once for each registered type, as the database opens.
    ///
    /// The database keeps each schema while it is open and hands them to the server as `session.schemas`, keyed by
    /// type name. Throw to refuse a type the server can never sync, such as one whose name it cannot use, so the
    /// mistake fails `Database.init` rather than the type's first send.
    func schema(for type: any Codable.Type) throws -> Schema

    /// The entities the server keeps for `snapshots`, exactly as it will keep them, such as one `CKRecord` for each
    /// value, with each reference snapshot folded into its holder's record or kept as a record of its own.
    ///
    /// `schemas` are `session.schemas`. Every snapshot holds JSON: a removal needs only its id, so it never becomes an
    /// entity. Where the server keeps less than a snapshot holds, such as dates to the millisecond, the entity keeps
    /// that much too, so `validate(roundTripsIn:)` reports the loss before a real value meets it.
    func encode(_ snapshots: [Database<Self>.Snapshot], using schemas: [String: Schema]) throws -> [Entity]

    /// The snapshots `entities` hold, every value's and every reference's, as `encode(_:using:)` received them, each
    /// with the server's tag.
    ///
    /// Reference snapshots come back as reference snapshots, however the entities fold them, since the database
    /// rebuilds relationships only from those.
    func decode(_ entities: [Entity], using schemas: [String: Schema]) throws -> [Database<Self>.Snapshot]

    /// Checks that samples of every registered type and reference come back from `encode(_:using:)` and
    /// `decode(_:using:)` as the app wrote them.
    ///
    /// The default builds the samples from `session`'s schemas, with the values that most often change on the way,
    /// such as decomposed Unicode, `Int64.max` and dates below the millisecond, and a reference snapshot for each
    /// reference, then checks them as `validate(_:against:using:)` does. Override it to check the server another way,
    /// which replaces the default.
    ///
    /// Nothing calls it on its own. Call it from `start(session:)` to stop a server that disagrees, or from a test with
    /// `Database.validate()`.
    ///
    /// - Throws: `DatabaseError.validation`, with one line for each disagreement.
    func validate(roundTripsIn session: Database<Self>.Session) throws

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

    /// Sends samples of every registered type and their references through `encode(_:using:)` and
    /// `decode(_:using:)`, and throws when any comes back different.
    public func validate(roundTripsIn session: Database<Self>.Session) throws {
        let database: Database<Self> = try session.open()
        let samples: (snapshots: [Database<Self>.Snapshot], lines: [String]) = try database.samples()
        var lines: [String] = samples.lines
        do {
            let entities: [Entity] = try encode(samples.snapshots, using: database.serverSchemas)
            lines += database.disagreements(entities, against: samples.snapshots, through: self)
        } catch {
            lines.append("encode(_:using:) threw \(error)")
        }
        guard lines.isEmpty else { throw DatabaseError.validation(lines) }
    }

    /// Checks that `entities` hold `snapshots` as the app wrote them, such as the entities a send is about to upload.
    ///
    /// It decodes `entities` with `decode(_:using:)` and compares each snapshot with the one that comes back, as the
    /// app reads them: decoded as `fetch` decodes, with missing keys filled, then encoded again. Key order, `1` against
    /// `1.0`, a missing optional, the order of a set and a moved asset file do not count, while a rounded date, a
    /// recomposed string or a lost digit do. Tags are the server's, and a removal has no JSON, so neither is compared.
    /// `session` supplies what the comparison reads them with: the app's types, their schemas and their assets.
    ///
    /// ```swift
    /// let records: [CKRecord] = try encode(batch, using: session.schemas)
    /// try validate(records, against: batch, using: session)
    /// ```
    ///
    /// It decodes every entity again and reads each value through its type, so a server may run it only while it is
    /// built, such as in debug builds.
    ///
    /// - Throws: `DatabaseError.validation`, with one line for each disagreement, such as
    ///   `{"id":"n1","type":"Note"} ~ $.created: 786543210.1234567 → 786543210.123`.
    public func validate(_ entities: [Entity], against snapshots: [Database<Self>.Snapshot], using session: Database<Self>.Session) throws(DatabaseError) {
        let lines: [String] = try session.open().disagreements(entities, against: snapshots, through: self)
        guard lines.isEmpty else { throw .validation(lines) }
    }
}

extension SyncableServer where Entity == Database<Self>.Snapshot {
    /// The snapshots themselves.
    public func encode(_ snapshots: [Database<Self>.Snapshot], using schemas: [String: Schema]) throws -> [Entity] {
        snapshots
    }

    /// The entities themselves.
    public func decode(_ entities: [Entity], using schemas: [String: Schema]) throws -> [Database<Self>.Snapshot] {
        entities
    }
}

extension SyncableServer where Zone == DefaultZone {
    /// The only zone there is, which the database stores as absent.
    public static var defaultZone: DefaultZone { .default }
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

/// The server of a database that never syncs, with values grouped by zone names.
public struct Local: SyncableServer {
    public typealias Zone = String

    /// `"Default"`, a name a cloud server's own zone can take too, so a file moving to one keeps every zone.
    public static let defaultZone: String = "Default"

    public init() {}
}

/// A database that never syncs.
public typealias LocalDatabase = Database<Local>
