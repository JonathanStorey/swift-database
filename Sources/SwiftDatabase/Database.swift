import CSQLite
public import Foundation
import Synchronization
public import Versioning

/// A SQLite database that stores Swift values.
///
/// Each `Storage` is its own SQLite file in one folder, so stores never block or slow each other.
///
/// Every call is synchronous. A `Mutex` gives one caller at a time exclusive use of each store's connection,
/// so a `Database` can be shared freely across threads and tasks.
public final class Database: Sendable {
    /// The folder holding one file per store, or `nil` to keep every store in memory.
    let folder: URL?
    /// Each open store's connection.
    let stores = Mutex<[Storage: Store]>([:])
    /// The schema of each registered type, keyed by type name, such as `"Note"`.
    public let schemas: [String: JSONSchema]
    /// Each registered type's merge, keyed by type name. It knows the type's schema, its `Mergeable` values
    /// and its `Identifiable` elements, so their choices apply to server saves.
    let merges: [String: DefaultMerge<JSONRepresentation>]
    let strategy = Mutex(KeepMerge<JSONRepresentation>.ours)
    /// The server values sync with, or `nil` to keep everything local.
    public let server: (any SyncableServer)?
    /// The sync running for each store, and for every store at once under `nil`, with the one queued after it.
    let runs = Mutex(Runs())

    /// Opens the database in `rootURL`, registers `types`, and syncs with `server` when there is one.
    ///
    /// The default store is `_default.sqlite`, and each named store is `<name>.sqlite`.
    ///
    /// Schemas live only in memory. A stored value the current type cannot decode is treated as missing.
    public convenience init(for types: [any Codable.Type], server: (any SyncableServer)? = nil) throws(Error) {
        try self.init(for: types, root: Database.rootURL, server: server)
    }

    /// Opens the database in `rootURL`, registers `types`, and syncs with `server` when there is one.
    public convenience init(for types: any Codable.Type..., server: (any SyncableServer)? = nil) throws(Error) {
        try self.init(for: types, root: Database.rootURL, server: server)
    }

    /// Opens the database in the folder at `root`, or with every store in memory when `root` is `nil`, registers
    /// `types`, and syncs with `server` when there is one.
    init(for types: [any Codable.Type] = [], root: URL?, server: (any SyncableServer)? = nil) throws(Error) {
        self.server = server
        schemas = try types.schemas()
        merges = types.merges()
        if let root {
            do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) } catch {
                throw Error(code: SQLITE_CANTOPEN, message: "\(error)")
            }
        }
        folder = root
        _ = try store(.default)
    }
}

extension Database {
    /// Schemas keyed by type name, the type's `String(describing:)`, such as `"Item"`.
    typealias Schemas = [String: JSONSchema]

    /// The folder holding one file per store: `Database` in Application Support, inside a folder named for the
    /// app's bundle identifier when it has one, since Application Support is shared by every app on macOS without
    /// a sandbox.
    public static let rootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "\(Bundle.main.bundleIdentifier.map { $0 + "/" } ?? "")Database")

    /// The side kept wherever a server save and unsynced local changes both changed a value differently.
    ///
    /// It applies to every type. A type or property that conforms to `Mergeable` settles its own conflicts first.
    public var mergeStrategy: KeepMerge<JSONRepresentation> {
        get { strategy.withLock { $0 } }
        set { strategy.withLock { $0 = newValue } }
    }

    /// An error reported by SQLite, or by the database using SQLite's result codes.
    public struct Error: Swift.Error {
        /// The SQLite result code, such as `SQLITE_CANTOPEN`.
        public let code: Int32
        /// A description of the failure.
        public let message: String
    }

    /// Runs one SQL statement with `arguments` bound in order in `storage`, and returns its rows.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = [], in storage: Storage = .default) throws(Error) -> [[String?]] {
        try store(storage).connection.withLock { (connection) throws(Error) in
            try connection.execute(sql, arguments)
        }
    }
}

extension Database.Error {
    /// Reads the message for `code` from `handle`, or SQLite's generic text when there is no connection.
    init(code: Int32, handle: OpaquePointer?) {
        let text: UnsafePointer<CChar>? = if let handle { sqlite3_errmsg(handle) } else { sqlite3_errstr(code) }
        self.init(code: code, message: text.map { String(cString: $0) } ?? "")
    }
}

private extension [any Codable.Type] {
    /// Each type's schema, keyed by type name.
    func schemas() throws(Database.Error) -> Database.Schemas {
        var schemas: Database.Schemas = [:]
        for type in self {
            do { schemas[String(describing: type)] = try JSONSchema(for: type) } catch {
                throw Database.Error(code: SQLITE_MISUSE, message: "Cannot describe \(type): \(error)")
            }
        }
        return schemas
    }

    /// Each type's merge, keyed by type name.
    func merges() -> [String: DefaultMerge<JSONRepresentation>] {
        reduce(into: [:]) { merges, type in merges[String(describing: type)] = DefaultMerge<JSONRepresentation>(for: type) }
    }
}
