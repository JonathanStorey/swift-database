import CSQLite
public import Foundation
import Synchronization
public import Versioning

/// A SQLite database that stores Swift values.
///
/// Each partition is its own SQLite file in one folder, so partitions never block or slow each other.
///
/// Every call is synchronous. A `Mutex` gives one caller at a time exclusive use of each partition's connection,
/// so a `Database` can be shared freely across threads and tasks.
public final class Database: Sendable {
    /// The folder holding one file per partition, or `nil` in memory.
    let folder: URL?
    /// Each open partition's connection, keyed by name, with `nil` for the default partition.
    let partitions = Mutex<[String?: Partition]>([:])
    /// The schema of each registered type, keyed by type name.
    public let schemas: Schemas
    /// Each registered type's merge, keyed by type name. It knows the type's schema, its `Mergeable` values
    /// and its `Identifiable` elements, so their choices apply to server saves.
    let merges: [String: DefaultMerge<JSONRepresentation>]
    let strategy = Mutex(KeepMerge<JSONRepresentation>.ours)

    /// Opens the database kept in `store` and registers `types`.
    ///
    /// The default partition is `_default.sqlite`, and each named partition is `<name>.sqlite`.
    ///
    /// Schemas live only in memory. A stored value the current type cannot decode is treated as missing.
    public init(for types: [any Codable.Type], store: Storage = .applicationSupport) throws(Error) {
        schemas = try types.schemas()
        merges = types.merges()
        if case .folder(let url) = store {
            do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch {
                throw Error(code: SQLITE_CANTOPEN, message: "\(error)")
            }
            folder = url
        } else {
            folder = nil
        }
        _ = try partition(nil)
    }

    /// Opens the database kept in `store` and registers `types`.
    public convenience init(for types: any Codable.Type..., store: Storage = .applicationSupport) throws(Error) {
        try self.init(for: types, store: store)
    }
}

extension Database {
    /// Schemas keyed by type name, the type's `String(describing:)`, such as `"Item"`.
    public typealias Schemas = [String: JSONSchema]

    /// Where a database keeps its partitions.
    public enum Storage: Sendable, Hashable {
        /// One SQLite file per partition in the folder at the URL, created when missing.
        case folder(URL)
        /// No files: every partition lives in memory and is gone when the database is released.
        case inMemory

        /// `Database` in Application Support, inside a folder named for the app's bundle identifier when it has one,
        /// since Application Support is shared by every app on macOS without a sandbox.
        public static var applicationSupport: Self {
            .folder(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "\(Bundle.main.bundleIdentifier.map { $0 + "/" } ?? "")Database"))
        }
    }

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

    /// Runs one SQL statement with `arguments` bound in order in `partition`, and returns its rows.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = [], in partition: String? = nil) throws(Error) -> [[String?]] {
        try self.partition(partition).connection.withLock { (connection) throws(Error) in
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
