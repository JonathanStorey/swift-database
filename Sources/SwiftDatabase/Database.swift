import CSQLite
public import Foundation
import Synchronization
public import Versioning

/// A SQLite database that stores Swift values.
///
/// Every call is synchronous. A `Mutex` gives one caller at a time exclusive use of the connection,
/// so a `Database` can be shared freely across threads and tasks.
public final class Database: Sendable {
    let connection: Mutex<Connection>
    /// The schema of each registered type, keyed by type name.
    public let schemas: Schemas
    /// Each registered type's merge, keyed by type name. It knows the type's schema, its `Mergeable` values
    /// and its `Identifiable` elements, so their choices apply to server saves.
    let merges: [String: DefaultMerge<JSONRepresentation>]
    let strategy = Mutex(KeepMerge<JSONRepresentation>.ours)

    /// Opens the database at `url`, or an in-memory database when `url` is `nil`,
    /// and registers `types`.
    ///
    /// The default is `database.sqlite` in Application Support, inside a folder named for the app's bundle
    /// identifier when it has one, since Application Support is shared by every app on macOS without a sandbox.
    ///
    /// Schemas live only in memory. A stored value the current type cannot decode is treated as missing.
    public init(
        for types: [any Codable.Type],
        url: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "\(Bundle.main.bundleIdentifier.map { $0 + "/" } ?? "")database.sqlite")
    ) throws(Error) {
        schemas = try types.schemas()
        merges = types.merges()
        let connection = try Connection(path: url.databasePath())
        try connection.configure()
        self.connection = Mutex(connection)
    }

    /// Opens the database at `url`, or an in-memory database when `url` is `nil`,
    /// and registers `types`.
    public convenience init(
        for types: any Codable.Type...,
        url: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "\(Bundle.main.bundleIdentifier.map { $0 + "/" } ?? "")database.sqlite")
    ) throws(Error) {
        try self.init(for: types, url: url)
    }
}

extension Database {
    /// Schemas keyed by type name, the type's `String(describing:)`, such as `"Item"`.
    public typealias Schemas = [String: JSONSchema]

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

    /// Runs one SQL statement with `arguments` bound in order and returns its rows.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = []) throws(Error) -> [[String?]] {
        try connection.withLock { (connection) throws(Error) in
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

private extension URL? {
    /// The path SQLite opens: `:memory:` for `nil`, otherwise the file path after creating its folder.
    func databasePath() throws(Database.Error) -> String {
        guard let self else { return ":memory:" }
        do {
            try FileManager.default.createDirectory(at: self.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw Database.Error(code: SQLITE_CANTOPEN, message: "\(error)")
        }
        return self.path(percentEncoded: false)
    }
}
