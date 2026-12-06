import CSQLite
import Dispatch
public import Foundation
import Synchronization
public import Versioning

/// A SQLite database that stores Swift values and syncs them with `Server`.
///
/// Every value is kept in one file, under the JSON text of its `Row.ID`. `LocalDatabase` never syncs.
///
/// Every call is synchronous except `sync()`. A `Mutex` gives one caller at a time exclusive use of the connection,
/// so a `Database` can be shared freely across threads and tasks.
public final class Database<Server: SyncableServer>: Sendable {
    let connection: Mutex<Connection>
    /// The schema of each registered type, keyed by type name, such as `"Note"`.
    public let schemas: [String: JSONSchema]
    /// The schema of each registered type with every property allowed to be missing, keyed by type name. An older
    /// version may never have written a property, so a value outside it is a newer version's.
    let olderSchemas: [String: JSONSchema]
    /// The schema of each registered type as the server describes it, keyed by type name.
    let serverSchemas: [String: Server.Schema]
    /// Each registered type's merge, keyed by type name. It knows the type's schema, its `Mergeable` values
    /// and its `Identifiable` elements, so their choices apply to server saves.
    let merges: [String: DefaultMerge<JSONRepresentation>]
    /// The properties that hold an `@Asset` of each type that has any, keyed by type name.
    let assetKeys: [String: Set<String>]
    /// Each `@Relationship` property, keyed by path, such as `"Note.tags"`: the type it points at, the property there
    /// pointing back, or `nil` for a pointer, and the kind of relationship its links belong to.
    let relationships: [String: (target: String, inverse: String?, relationship: AnyReference.Relationship)]
    /// The folder of asset files: `<file>.assets` beside the database file, or a temporary folder in memory.
    let assets: URL
    /// Whether the asset folder goes away with the database, as an in-memory database's does.
    let removesAssets: Bool
    let strategy = Mutex(KeepMerge<JSONRepresentation>.ours)
    let kinds = Mutex<JSONDefaults>([.booleans, .numbers, .strings, .collections])
    /// The server values sync with.
    public let server: Server
    /// The sync running, with the one queued after it.
    let runs = Mutex(Runs())
    /// Each observer's handler, with how many committed transactions wait for them.
    let observers = Mutex(Observers())
    /// The serial queue that hands committed transactions to observers, in order.
    let delivery = DispatchQueue(label: "SwiftDatabase.observers")
    /// The server's start, once it has begun, until it fails.
    let started = Mutex<Task<Void, any Swift.Error>?>(nil)

    /// Opens the database in `file`, or in memory when `file` is `nil`, registers `types`, and syncs with `server`.
    ///
    /// Asset files live in `<file>.assets` beside it. A type with an `@Asset` below its top level throws, since no
    /// server can send it as a file.
    ///
    /// Schemas live only in memory. A key an older version never wrote is filled as `defaults` says, and a stored
    /// value the current type still cannot decode is fetched as missing. A type the server refuses in `schema(for:)`
    /// throws, and so do two types with one name, such as `Library.Item` and `Store.Item`, and a type named
    /// `AnyReference`, a name the database keeps for the links it registers itself.
    ///
    /// Relationships are paired here, from the types alone: two types that point at each other with exactly one
    /// `@Relationship` property each are one relationship's two sides. More than one property on a side throws, since
    /// nothing tells them apart, and so do a `@Relationship` below a type's top level and a cascade from a holder that
    /// does not own its targets, as ``Relationship/DeleteRule/cascade`` says.
    public init(for types: [any Codable.Type], server: Server, file: URL?) throws(Error) {
        if let reserved = types.first(where: { String(describing: $0) == AnyReference.typeName }) {
            throw DatabaseError(code: SQLITE_MISUSE, message: "\(String(reflecting: reserved)) is named \(AnyReference.typeName), which the database keeps for relationships.")
        }
        let types = types + [AnyReference.self]
        self.server = server
        schemas = try types.schemas { type in try JSONSchema(for: type) }
        olderSchemas = schemas.mapValues(\.allowingMissingKeys)
        serverSchemas = try types.schemas(server.schema(for:))
        merges = types.merges()
        assetKeys = try schemas.assetKeys()
        relationships = try schemas.relationships()
        assets = file.map { $0.deletingLastPathComponent().appending(path: $0.lastPathComponent + ".assets", directoryHint: .isDirectory) }
            ?? URL.temporaryDirectory.appending(path: UUID().uuidString + ".assets", directoryHint: .isDirectory)
        removesAssets = file == nil
        let path: String
        if let file {
            do { try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) } catch {
                throw Error(code: SQLITE_CANTOPEN, message: "\(error)")
            }
            path = file.path(percentEncoded: false)
        } else {
            path = ":memory:"
        }
        let connection = try Connection(path: path)
        try connection.configure()
        self.connection = Mutex(connection)
        try removeUnusedAssets()
    }

    deinit {
        if removesAssets { try? FileManager.default.removeItem(at: assets) }
    }

    /// Opens the database in `defaultFile`, registers `types`, and syncs with `server`.
    public convenience init(for types: [any Codable.Type], server: Server) throws(Error) {
        try self.init(for: types, server: server, file: Self.defaultFile)
    }

    /// Opens the database in `defaultFile`, registers `types`, and syncs with `server`.
    public convenience init(for types: any Codable.Type..., server: Server) throws(Error) {
        try self.init(for: types, server: server, file: Self.defaultFile)
    }
}

extension Database where Server == Local {
    /// Opens the local database in `defaultFile` and registers `types`.
    public convenience init(for types: any Codable.Type...) throws(Error) {
        try self.init(for: types, server: Local(), file: Self.defaultFile)
    }

    /// Opens the local database in `file`, or in memory when `file` is `nil`, and registers `types`.
    public convenience init(for types: [any Codable.Type], file: URL?) throws(Error) {
        try self.init(for: types, server: Local(), file: file)
    }
}

/// An error reported by SQLite, or by the database using SQLite's result codes.
public struct DatabaseError: Error {
    /// The SQLite result code, such as `SQLITE_CANTOPEN`.
    public let code: Int32
    /// A description of the failure.
    public let message: String
}

extension Database {
    public typealias Error = DatabaseError

    /// The file used when none is named: `<Server>.sqlite` in a `Database` folder in Application Support, inside a
    /// folder named for the app's bundle identifier when it has one, since Application Support is shared by every
    /// app on macOS without a sandbox.
    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "\(Bundle.main.bundleIdentifier.map { $0 + "/" } ?? "")Database/\(Server.self).sqlite")
    }

    /// The side kept wherever a server save and unsynced local changes both changed a value differently.
    ///
    /// It applies to every type. A type or property that conforms to `Mergeable` settles its own conflicts first.
    public var mergeStrategy: KeepMerge<JSONRepresentation> {
        get { strategy.withLock { $0 } }
        set { strategy.withLock { $0 = newValue } }
    }

    /// The kinds of property `fetch` fills when a stored value lacks its key, as a value saved by an older version
    /// does.
    ///
    /// It starts as `[.booleans, .numbers, .strings, .collections]`. A type that conforms to `JSONDefaultable`
    /// supplies its own default, even when this is empty. A value that lacks a key nothing fills is fetched as
    /// missing.
    public var defaults: JSONDefaults {
        get { kinds.withLock { $0 } }
        set { kinds.withLock { $0 = newValue } }
    }

    /// One stored value, as the database hands it to a server and a server hands it back.
    public struct Row: Identifiable, Sendable, Hashable {
        public let id: ID
        /// The value encoded as JSON, or `nil` for a removal.
        public let json: Data?
        /// Opaque bytes from the server, such as an eTag or sync metadata, or `nil` when there are none.
        public let tag: Data?
        /// Opaque bytes the server saved about its last refusal of this row, or `nil` when there is none. Any write
        /// but the server's next `save(error:for:)` clears it.
        public let error: Data?
        /// The difference that takes `json` back to the last synced value, or `nil` when there is nothing to send,
        /// or the row was built by a server. Its paths name what changed: a value never synced reverts to nothing, so
        /// a difference at the root names every key.
        public internal(set) var revert: JSONDifference?

        public init(id: ID, json: Data?, tag: Data?, error: Data? = nil) {
            self.id = id
            self.json = json
            self.tag = tag
            self.error = error
        }
    }

    /// Runs one SQL statement with `arguments` bound in order, and returns its rows.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = []) throws(Error) -> [[String?]] {
        try connection.withLock { (connection) throws(Error) in
            try connection.execute(sql, arguments)
        }
    }
}

extension DatabaseError {
    /// The error a server's session throws once its database was released.
    public static var closed: DatabaseError { DatabaseError(code: SQLITE_MISUSE, message: "The database was released.") }

    /// Reads the message for `code` from `handle`, or SQLite's generic text when there is no connection.
    init(code: Int32, handle: OpaquePointer?) {
        let text: UnsafePointer<CChar>? = if let handle { sqlite3_errmsg(handle) } else { sqlite3_errstr(code) }
        self.init(code: code, message: text.map { String(cString: $0) } ?? "")
    }
}

private extension JSONSchema {
    /// This schema with every object property allowed to be missing, at every level.
    var allowingMissingKeys: JSONSchema {
        switch self {
        case .annotated(let schema, let annotations): .annotated(schema.allowingMissingKeys, annotations)
        case .optional(let wrapped): .optional(wrapped.allowingMissingKeys)
        case .array(let items): .array(items.allowingMissingKeys)
        case .set(let items): .set(items.allowingMissingKeys)
        case .dictionary(let values): .dictionary(values.allowingMissingKeys)
        case .object(let properties, let title):
            .object(properties.map { (key: $0.key, value: JSONSchema.optional($0.value.allowingMissingKeys)) }, title: title)
        default: self
        }
    }
}

private extension [any Codable.Type] {
    /// Each type's schema as `describe` gives it, keyed by type name.
    ///
    /// Two types with one name, such as `Library.Item` and `Store.Item`, throw, since their values would share a
    /// schema and a server's record type. One type registered twice is the same type, so it does not.
    func schemas<Schema>(_ describe: (any Codable.Type) throws -> Schema) throws(DatabaseError) -> [String: Schema] {
        var schemas: [String: Schema] = [:], fullNames: [String: String] = [:]
        for type in self {
            let name = String(describing: type), fullName = String(reflecting: type)
            if let other = fullNames.updateValue(fullName, forKey: name), other != fullName {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(other) and \(fullName) are both named \(name).")
            }
            do { schemas[name] = try describe(type) } catch {
                throw DatabaseError(code: SQLITE_MISUSE, message: "Cannot describe \(type): \(error)")
            }
        }
        return schemas
    }

    /// Each type's merge, keyed by type name.
    func merges() -> [String: DefaultMerge<JSONRepresentation>] {
        reduce(into: [:]) { merges, type in merges[String(describing: type)] = DefaultMerge<JSONRepresentation>(for: type) }
    }
}
