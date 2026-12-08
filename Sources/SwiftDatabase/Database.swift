import CSQLite
import Dispatch
public import Foundation
import Synchronization
// Re-exported, so `import SwiftDatabase` alone names `JSONDefaultable`, `Mergeable`, `JSONFilter` and the other types
// the API is built on.
@_exported public import Versioning

#if canImport(os)
import os

private let logger = Logger(subsystem: "SwiftDatabase", category: "Database")
#endif

/// A SQLite database that stores Swift values and syncs them with `Server`.
///
/// Every value is kept in one file, under the JSON text of its `Snapshot.ID`. `LocalDatabase` never syncs.
///
/// Every call is synchronous except `sync()`. A `Mutex` gives one caller at a time exclusive use of the connection,
/// so a `Database` can be shared freely across threads and tasks.
public final class Database<Server: SyncableServer>: Sendable {
    let connection: Mutex<Connection>
    /// The schema of each registered type, keyed by type name, such as `"Note"`. A server reads them, or its own
    /// description of them, as `session.schemas`.
    let schemas: [String: JSONSchema]
    /// The schema of each registered type with every property allowed to be missing, keyed by type name. An older
    /// version may never have written a property, so a value outside it is a newer version's.
    let olderSchemas: [String: JSONSchema]
    /// The schema of each registered type as the server describes it, keyed by type name.
    let serverSchemas: [String: Server.Schema]
    /// Each registered type, and the reference rows' type whenever a type has a reference, keyed by type name.
    ///
    /// A metatype never changes, so sharing them is safe, though Swift cannot prove it for a protocol's metatypes.
    nonisolated(unsafe) let types: [String: any Codable.Type]
    /// Each registered type's merge, keyed by type name, and the reference rows' own, which keeps the later timestamp.
    /// It knows the type's schema, its `Mergeable` values and its `Identifiable` elements, so their choices apply to
    /// server saves.
    let merges: [String: DefaultMerge<JSONRepresentation>]
    /// The properties that hold an `@Asset` of each type that has any, keyed by type name.
    let assetKeys: [String: Set<String>]
    /// The folder of asset files: `<file>.assets` beside the database file, or a temporary folder in memory.
    let assets: URL
    /// Whether the asset folder goes away with the database, as an in-memory database's does.
    let removesAssets: Bool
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
    /// `mainContext`, once made. It holds the database too, so both live as long as either is used.
    let _mainContext = Mutex<Context?>(nil)
    /// The observer rebuilding every index holding text as the system's language changes, on Apple platforms.
    nonisolated(unsafe) private var localeChange: (any NSObjectProtocol)?

    /// Opens the database in `file`, or in memory when `file` is `nil`, registers `types`, and syncs with `server`.
    ///
    /// A file belongs to no server, so an app can open it with `Local` while it is built, then with a cloud server,
    /// and keep every value. A file another server synced is taken over as it opens: that server's tokens and tags
    /// are dropped, every value waits to be sent, and values in a zone `server` cannot decode, such as one shared
    /// from another account, are deleted. Values without a zone move to `server`'s `defaultZone` when its zone is not
    /// optional.
    ///
    /// Asset files live in `<file>.assets` beside it. A type with an `@Asset` below its top level throws, since no
    /// server can send it as a file.
    ///
    /// Schemas live only in memory. A key an older version never wrote is filled as `fetch` describes, and a stored
    /// value the current type still cannot decode is fetched as missing. A type the server refuses in `schema(for:)`
    /// throws, and so do two types with one name, such as `Library.Item` and `Store.Item`, a type named `Reference`,
    /// the name of the reference rows, a type whose name begins `DataStorage_`, as values stored under a key are named,
    /// and relationships that do not pair, such as a `from:` naming a property that does not point back. Whenever
    /// a type has a reference, `server` describes the reference rows too, as `Reference`.
    ///
    /// Every registered type can also be stored under a key, with `@DataStorage` or `Context.insert(_:forKey:)`, so
    /// `session.schemas` names each type twice: `Preferences` for its values and `DataStorage_Preferences` for those
    /// stored under keys, with one schema.
    public init(for types: [any Codable.Type], server: Server, file: URL? = Database.defaultFile) throws(Error) {
        self.server = server
        let described: [String: JSONSchema] = try types.schemas { type in try JSONSchema(for: type) }
        let referenceType: String = String(describing: Relationship.Reference.self)
        guard described[referenceType] == nil else {
            throw .schema("\(referenceType) is the type name of the database's reference rows, so a registered type cannot use it.")
        }
        if let name: String = described.keys.first(where: \.isStorageName) {
            throw .schema("\(name) is how values stored under a key are named, so a registered type cannot use it.")
        }
        schemas = described.addingStorage()
        // Checked here, and paired again by each `Context`, so the database itself holds no relationships.
        let references = try schemas.relationships()
        olderSchemas = schemas.mapValues(\.allowingMissingKeys)
        // A type the server refuses is the server's error, kept as it threw it. The reference rows are described too,
        // whenever a type has a reference, so the server can refuse them or work out their layout like any type's.
        let synced: [any Codable.Type] = references.isEmpty ? types : types + [Relationship.Reference.self]
        serverSchemas = try synced.schemas { type in
            do { return try server.schema(for: type) } catch { throw DatabaseError.server(error) }
        }.addingStorage()
        self.types = Dictionary(synced.map { (String(describing: $0), $0) }, uniquingKeysWith: { first, _ in first })
        merges = synced.merges().addingStorage()
        assetKeys = try schemas.assetKeys()
        assets = file.map { $0.deletingLastPathComponent().appending(path: $0.lastPathComponent + ".assets", directoryHint: .isDirectory) }
            ?? URL.temporaryDirectory.appending(path: UUID().uuidString + ".assets", directoryHint: .isDirectory)
        removesAssets = file == nil
        let path: String
        if let file {
            do { try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) } catch {
                throw .table(code: SQLITE_CANTOPEN, message: "\(error)")
            }
            path = file.path(percentEncoded: false)
        } else {
            path = ":memory:"
        }
        let connection = try Connection(path: path)
        try connection.configure()
        try connection.keep(indexes: try types.indexes(in: schemas))
        self.connection = Mutex(connection)
        try adopt()
        try removeUnusedAssets()
        #if canImport(Darwin)
        // A language changed while the app runs can reorder text at once, so the indexes follow it at once, not at the
        // next open.
        localeChange = NotificationCenter.default.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            do throws(Error) {
                try self?.connection.withLock { (connection) throws(Error) in try connection.reindexText() }
            } catch {
                self?.log("indexes holding text not rebuilt for the new language: \(error)")
            }
        }
        #endif
    }

    deinit {
        if let localeChange { NotificationCenter.default.removeObserver(localeChange) }
        if removesAssets { try? FileManager.default.removeItem(at: assets) }
    }

    /// Opens the database in `file`, or in memory when `file` is `nil`, registers `types`, and syncs with `server`.
    public convenience init(for types: any Codable.Type..., server: Server, file: URL? = Database.defaultFile) throws(Error) {
        try self.init(for: types, server: server, file: file)
    }
}

extension Database where Server == Local {
    /// Opens the local database in `file`, or in memory when `file` is `nil`, and registers `types`.
    public convenience init(for types: [any Codable.Type], file: URL? = Database.defaultFile) throws(Error) {
        try self.init(for: types, server: Local(), file: file)
    }

    /// Opens the local database in `file`, or in memory when `file` is `nil`, and registers `types`.
    public convenience init(for types: any Codable.Type..., file: URL? = Database.defaultFile) throws(Error) {
        try self.init(for: types, server: Local(), file: file)
    }
}

/// Every error the package throws, by where it comes from, as `DecodingError` names its failures.
///
/// ```swift
/// do { notes = try context.fetch(Note.self, where: predicate) } catch .predicate(let error) { alert = error.localizedDescription }
/// do { try await context.refresh() } catch .server(let error as CKError) where error.code == .networkUnavailable { … }
/// ```
public enum DatabaseError: Error {
    /// The table failed: the file could not open, the disk is full, the file is corrupt. `code` is SQLite's result
    /// code, such as `SQLITE_CANTOPEN`.
    case table(code: Int32, message: String)
    /// A registered type cannot be stored as declared, found as the database opens, such as relationships that do not
    /// pair or two types with one name, or a key path a context cannot reference through, such as one that is not a
    /// `@Reference` or `@References` pointing at the target's type.
    case schema(String)
    /// `Predicate.evaluate` threw while a predicate ran in Swift on a context's drafts, such as one reading past the end
    /// of an array.
    case predicate(any Error)
    /// SQLite cannot run part of a predicate exactly as Swift does, such as a computed property or a method, which the
    /// message names, as SwiftData's `unsupportedPredicate`. A query never decodes every value to run it in Swift:
    /// fetch with the parts SQLite runs, then filter in Swift.
    ///
    /// ```swift
    /// let overdue: [Note] = try context.fetch(Note.self, where: #Predicate { !$0.isDone }).filter(\.isOverdue)
    /// ```
    case unsupportedPredicate(String)
    /// The server failed, with its error as it threw it, such as a `CKError`, a `URLError` or a `CancellationError`.
    case server(any Error)
    /// Values changed on their way through the server's entities, one line for each change, such as
    /// `{"id":"n1","type":"Note"} ~ $.created: 786543210.1234567 → 786543210.123`, as Core Data's
    /// `validateForInsert()` lists each failure in one error.
    case validation([String])
    /// The database was released, so the server's session that threw it can do nothing more.
    case closed
}

extension DatabaseError: LocalizedError {
    /// The message each case carries, so `localizedDescription` and SwiftUI's `alert(isPresented:error:actions:)` show
    /// it, such as the `.schema` reason.
    public var errorDescription: String? {
        switch self {
        case .table(let code, let message): "SQLite error \(code): \(message)"
        case .schema(let message), .unsupportedPredicate(let message): message
        case .predicate(let error), .server(let error): error.localizedDescription
        case .validation(let lines): lines.joined(separator: "\n")
        case .closed: "The database was released."
        }
    }
}

extension Database {
    public typealias Error = DatabaseError

    /// The file used when none is named: `Database.sqlite` in a `Database` folder in Application Support, inside a
    /// folder named for the app's bundle identifier when it has one, since Application Support is shared by every
    /// app on macOS without a sandbox. It is the same for every server, so switching servers keeps the data.
    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "\(Bundle.main.bundleIdentifier.map { $0 + "/" } ?? "")Database/Database.sqlite")
    }

    /// One stored value of any registered type, as the database hands it to a server and a server hands it back, as
    /// SwiftData's `DefaultSnapshot` carries a model to and from a custom `DataStore`.
    ///
    /// It is the row as it stood when it was read: the value's address, its JSON, and the server's tag for it.
    public struct Snapshot: Identifiable, Sendable, Hashable {
        public let id: ID
        /// The value encoded as JSON, or `nil` for a removal.
        public let json: Data?
        /// Opaque bytes from the server, such as an eTag or sync metadata, or `nil` when there are none.
        public let tag: Data?
        /// Why the server last refused this value, as it saved it with `save(failure:for:)`, or `nil` when it has not
        /// or it can no longer be decoded. Any other write to the row clears it.
        public let failure: Server.Failure?
        /// The patch that takes `json` back to the last synced value, or `nil` when there is nothing to send, or the
        /// snapshot was built by a server. Its paths name what changed: a value never synced patches back to nothing,
        /// so a patch at the root names every key.
        public internal(set) var patch: JSONDifference?

        /// A snapshot a server builds from what it fetched, such as in `decode(_:using:)`, to hand to a session's
        /// `merge(snapshot:)` or `rebase(snapshot:)`: `json` is `nil` for a removal, and `tag` is the service's version
        /// of the value.
        public init(id: ID, json: Data?, tag: Data?, failure: Server.Failure? = nil) {
            self.id = id
            self.json = json
            self.tag = tag
            self.failure = failure
        }
    }

    /// Runs one SQL statement with `arguments` bound in order, and returns its rows: each column is `Data` for a blob,
    /// `nil` for `NULL`, and a `String` of its text otherwise.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = []) throws(Error) -> [[(any Sendable)?]] {
        try connection.withLock { (connection) throws(Error) in
            try connection.execute(sql, arguments)
        }
    }
}

extension Database {
    /// The SQL condition, and its arguments, that match every value in `zone`.
    static func condition(for zone: Server.Zone) -> (String, [(any Sendable)?]) {
        let json = JSONRepresentation(identifier: zone)
        return json == .null ? ("id -> '$.zone' IS NULL", []) : ("id -> '$.zone' = json(?)", [json.text])
    }

    /// Reports a problem with one value, in the form `{"id":"42","type":"Item"} message`.
    func log(_ message: String, for id: Snapshot.ID) {
        log("\(id.text) \(message)")
    }

    /// Reports a problem.
    func log(_ text: String) {
        #if canImport(os)
        logger.debug("\(text, privacy: .public)")
        #else
        FileHandle.standardError.write(Data((text + "\n").utf8))
        #endif
    }
}

extension DatabaseError {
    /// Reads the message for `code` from `handle`, or SQLite's generic text when there is no connection.
    init(code: Int32, handle: OpaquePointer?) {
        let text: UnsafePointer<CChar>? = if let handle { sqlite3_errmsg(handle) } else { sqlite3_errstr(code) }
        self = .table(code: code, message: text.map { String(cString: $0) } ?? "")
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
    /// schema and a server's record type. One type registered twice is the same type, so it does not. A
    /// `DatabaseError` from `describe`, such as a server's refusal, is thrown as it is.
    func schemas<Schema>(_ describe: (any Codable.Type) throws -> Schema) throws(DatabaseError) -> [String: Schema] {
        var schemas: [String: Schema] = [:], fullNames: [String: String] = [:]
        for type in self {
            let name = String(describing: type), fullName = String(reflecting: type)
            if let other = fullNames.updateValue(fullName, forKey: name), other != fullName {
                throw .schema("\(other) and \(fullName) are both named \(name).")
            }
            do { schemas[name] = try describe(type) } catch let error as DatabaseError { throw error } catch {
                throw .schema("Cannot describe \(type): \(error)")
            }
        }
        return schemas
    }

    /// Each type's merge, keyed by type name.
    func merges() -> [String: DefaultMerge<JSONRepresentation>] {
        reduce(into: [:]) { merges, type in merges[String(describing: type)] = DefaultMerge<JSONRepresentation>(for: type) }
    }

    /// The SQL creating each index an `Indexed` type names, keyed by the index's name, such as
    /// `Note($.isArchived, $.title)`.
    ///
    /// Each holds one type's values, by type and zone, then by each property written exactly as a predicate reads it and a sort
    /// orders it, so SQLite finds it serves them: with the value a missing key reads as, and text with the collation
    /// `SortDescriptor(\.title)` sorts by, or `String`'s own where that sort runs in Swift.
    ///
    /// - Throws: `.schema` for a key path that is not a stored property's, such as a computed one or a reference.
    func indexes(in schemas: [String: JSONSchema]) throws(DatabaseError) -> [String: String] {
        /// Each index's key paths, with the path in the JSON each reads, opened from the metatype.
        func paths<T: Codable & Indexed>(of type: T.Type) -> [[(keyPath: AnyKeyPath, path: JSONRepresentation.Path?)]] {
            T.indexes.map { $0.map { ($0, JSONRepresentation.Path(keyPath: $0)) } }
        }
        #if canImport(Darwin)
        let textCollation: String = "LOCALIZED_STANDARD"
        #else
        let textCollation: String = "SWIFT"
        #endif
        var indexes: [String: String] = [:]
        for case let type as any (Codable & Indexed).Type in self {
            let name: String = String(describing: type)
            let schema: JSONSchema? = schemas[name]
            for keyPaths in paths(of: type) where !keyPaths.isEmpty {
                // Every query reads one type in one zone, so they lead. The type leads too, though the index holds
                // only its values, since SQLite, lacking statistics, would favor `values_type` over an index whose
                // first column is matched by `IS NULL`, as the default zone is.
                var columns: [String] = ["id ->> '$.type'", "id -> '$.zone'"]
                var keys: [String] = []
                for (keyPath, path) in keyPaths {
                    guard let path, let location: String = path.sqlLiteral, let stored: JSONSchema = schema?.schema(at: path), schema?.reference(at: path) == nil else {
                        throw .schema("\(name).indexes names \(keyPath), which is not a stored property.")
                    }
                    var column: String = "value ->> \(location)"
                    if let missing: String = schema?.missingValue(at: path) { column = "COALESCE(\(column), \(missing))" }
                    if case .string(let cases, let format, _) = stored.unwrapped, cases == nil, format == nil { column += " COLLATE \(textCollation)" }
                    columns.append(column)
                    keys.append(String(location.dropFirst().dropLast()))
                }
                let index: String = "\(name)(\(keys.joined(separator: ", ")))"
                indexes[index] = #"CREATE INDEX "\#(index)" ON "values" (\#(columns.joined(separator: ", "))) WHERE id ->> '$.type' = \#(name.sqlLiteral)"#
            }
        }
        return indexes
    }
}

extension JSONRepresentation {
    /// This object with each of `keys` taken from `other` instead, and left out where `other` has none.
    func replacing(_ keys: Set<String>, from other: JSONRepresentation?) -> JSONRepresentation {
        guard case .object(var object) = self else { return self }
        object.removeAll { keys.contains($0.key) }
        if case .object(let old)? = other { object += old.filter { keys.contains($0.key) } }
        return .object(object)
    }
}

extension JSONSchema {
    /// The top-level keys of `value` whose values this schema does not contain, such as another version's change of
    /// type or a case this version does not know.
    ///
    /// The schema must let every property be missing, as `olderSchemas` do, so each key is checked on its own.
    func incompatibleKeys(in value: JSONRepresentation) -> Set<String> {
        guard case .object(let pairs) = value else { return [] }
        return Set(pairs.filter { !contains(.object([$0])) }.map(\.key))
    }
}
