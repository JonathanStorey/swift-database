import CSQLite
import Foundation
import Versioning

/// Owns one `sqlite3` connection and closes it exactly once.
///
/// It is noncopyable, so the handle can never be duplicated or outlive its owner.
struct Connection: ~Copyable {
    let handle: OpaquePointer

    init(path: String) throws(DatabaseError) {
        var handle: OpaquePointer?
        // The owning `Mutex` already serializes access, so SQLite's own mutex is unnecessary.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let error = DatabaseError(code: code, handle: handle)
            sqlite3_close_v2(handle)
            throw error
        }
        self.handle = handle
    }

    deinit {
        sqlite3_close_v2(handle)
    }
}

extension Connection {
    /// Turns on write-ahead logging, which lets most commits skip waiting for the disk,
    /// and creates the tables that hold every stored value and what is known of the server.
    ///
    /// - `id`: the server's identifier for the value, as JSON with sorted keys and no `null` fields.
    /// - `value`: the value encoded as JSON, or `NULL` for a deleted value whose deletion has not synced yet.
    /// - `patch`: the `JSONDifference` that takes `value` back to the last synced value, or `NULL` when in sync.
    /// - `tag`: optional opaque bytes, such as an eTag or sync metadata.
    /// - `error`: optional opaque bytes the server saved about its last refusal, cleared by any other write.
    ///
    /// The identifier's `type` and `zone` are indexed, so a query on either reads only what it needs, and so are both
    /// ends of every reference, a row of type `Reference`, which the `references` view reads as `source` and `target`
    /// columns.
    ///
    /// The `SWIFT` collation compares text as Swift's `String` does, so `"é"` written as one scalar equals `"e"` with a
    /// combining accent, as it does in a `Predicate`. Each `JSONFilter.StringMethod` is a function of
    /// its name, such as `contains(value ->> '$.title', 'ab')`, which tests text with the method itself and is `0` for
    /// anything else, and `character_count` counts text's characters as `String.count` does.
    func configure() throws(DatabaseError) {
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        // Each collation compares text as Swift does, so SQL filters and sorts exactly as Swift would: `SWIFT` with
        // `String`'s own `<` and `==`, the others with the `String.StandardComparator` a `SortDescriptor` names. The
        // context pointer numbers them from 1, since a C callback captures nothing. An `Indexed` type's index holds
        // text in one of them, which `reindexText()` rebuilds when the system or its language changes. Linux's
        // Foundation has no localized comparators, so there a sort by one runs in Swift.
        for (index, name) in Self.collations.enumerated() {
            let code: Int32 = sqlite3_create_collation_v2(handle, name, SQLITE_UTF8, UnsafeMutableRawPointer(bitPattern: index + 1), { context, lhsCount, lhsBytes, rhsCount, rhsBytes in
                let lhs: String = String(decoding: UnsafeRawBufferPointer(start: lhsBytes, count: Int(lhsCount)), as: UTF8.self)
                let rhs: String = String(decoding: UnsafeRawBufferPointer(start: rhsBytes, count: Int(rhsCount)), as: UTF8.self)
                var comparator: String.StandardComparator?
                switch Int(bitPattern: context) {
                case 2: comparator = .lexical
                #if canImport(Darwin)
                case 3: comparator = .localized
                case 4: comparator = .localizedStandard
                #endif
                default: comparator = nil
                }
                guard let comparator else { return lhs < rhs ? -1 : lhs == rhs ? 0 : 1 }
                return switch comparator.compare(lhs, rhs) {
                case .orderedAscending: -1
                case .orderedSame: 0
                case .orderedDescending: 1
                }
            }, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        }
        // Each function tests text with the `String` method it is named after, so SQL filters exactly as a `Predicate`
        // does. The context pointer numbers them from 1, as the collations'.
        for (index, method) in JSONFilter.StringMethod.allCases.enumerated() {
            let code: Int32 = sqlite3_create_function_v2(handle, method.rawValue, 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, UnsafeMutableRawPointer(bitPattern: index + 1), { context, _, arguments in
                guard let arguments, sqlite3_value_type(arguments[0]) == SQLITE_TEXT, sqlite3_value_type(arguments[1]) == SQLITE_TEXT,
                      let stringBytes = sqlite3_value_text(arguments[0]), let otherBytes = sqlite3_value_text(arguments[1]) else {
                    return sqlite3_result_int(context, 0)
                }
                let string: String = String(decoding: UnsafeBufferPointer(start: stringBytes, count: Int(sqlite3_value_bytes(arguments[0]))), as: UTF8.self)
                let other: String = String(decoding: UnsafeBufferPointer(start: otherBytes, count: Int(sqlite3_value_bytes(arguments[1]))), as: UTF8.self)
                var result: Bool = false
                switch JSONFilter.StringMethod.allCases[Int(bitPattern: sqlite3_user_data(context)) - 1] {
                case .contains:
                    // The expression a predicate builds, since it calls `Collection.contains(_:)`, which Foundation's
                    // `StringProtocol.contains(_:)` would shadow here, and the two differ on the empty string.
                    let expression = PredicateExpressions.CollectionContainsCollection(base: PredicateExpressions.Value(string), other: PredicateExpressions.Value(other))
                    result = (try? expression.evaluate(PredicateBindings())) ?? false
                case .startsWith:
                    result = string.starts(with: other)
                case .localizedStandardContains:
                    result = string.localizedStandardContains(other)
                }
                sqlite3_result_int(context, result ? 1 : 0)
            }, nil, nil, nil)
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        }
        // `String.count`, which counts characters, where SQLite's `length()` counts scalars. `NULL` for anything else.
        let code: Int32 = sqlite3_create_function_v2(handle, "character_count", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments, sqlite3_value_type(arguments[0]) == SQLITE_TEXT, let bytes = sqlite3_value_text(arguments[0]) else {
                return sqlite3_result_null(context)
            }
            let string: String = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[0]))), as: UTF8.self)
            sqlite3_result_int64(context, Int64(string.count))
        }, nil, nil, nil)
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        try execute(#"CREATE TABLE IF NOT EXISTS "values" (id TEXT PRIMARY KEY, value TEXT, patch TEXT, tag BLOB, error BLOB) STRICT, WITHOUT ROWID"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_type ON "values" (id ->> '$.type')"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_zone ON "values" (id -> '$.zone')"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_pending ON "values" (id) WHERE patch IS NOT NULL"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_source ON "values" (value -> '$.source') WHERE id ->> '$.type' = 'Reference'"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_target ON "values" (value -> '$.target') WHERE id ->> '$.type' = 'Reference'"#)
        try execute(#"""
            CREATE VIEW IF NOT EXISTS "references" AS SELECT id, value -> '$.source' AS source, value -> '$.target' AS target
            FROM "values" WHERE id ->> '$.type' = 'Reference' AND value IS NOT NULL
            """#)
        // What is known of the server: `token`, encoded as JSON, and `account`, the account last synced.
        try execute("CREATE TABLE IF NOT EXISTS sync (name TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT, WITHOUT ROWID")
        // The system and language every index holding text was ordered under, in one row.
        try execute("CREATE TABLE IF NOT EXISTS collation (stamp TEXT NOT NULL) STRICT")
        try reindexText()
    }

    /// The collations `configure()` registers, in the order their context pointers number them.
    #if canImport(Darwin)
    static let collations: [String] = ["SWIFT", "LEXICAL", "LOCALIZED", "LOCALIZED_STANDARD"]
    #else
    static let collations: [String] = ["SWIFT", "LEXICAL"]
    #endif

    /// Rebuilds every index holding text when the system or its language changed since they were ordered, since a new
    /// version or language can compare text differently, and an index out of its collation's order misses values and
    /// fails to delete them, as SQLite's `REINDEX` documentation warns.
    func reindexText() throws(DatabaseError) {
        let stamp: String = ProcessInfo.processInfo.operatingSystemVersionString + " " + Locale.current.identifier
        guard try execute("SELECT stamp FROM collation").first?.first as? String != stamp else { return }
        for name in Self.collations {
            try execute("REINDEX \(name)")
        }
        try execute("DELETE FROM collation")
        try execute("INSERT INTO collation (stamp) VALUES (?)", [stamp])
    }

    /// Builds each of `indexes`, the SQL creating it keyed by its name, unless it is there as written, and drops every
    /// other index an `Indexed` type named, whose names hold `(`, so the file holds exactly the indexes the types name.
    func keep(indexes: [String: String]) throws(DatabaseError) {
        var existing: [String: String] = [:]
        for columns in try execute(#"SELECT name, sql FROM sqlite_master WHERE type = 'index' AND tbl_name = 'values' AND instr(name, '(') > 0"#) {
            guard let name = columns[0] as? String, let sql = columns[1] as? String else { continue }
            existing[name] = sql
        }
        for (name, sql) in existing where indexes[name] != sql {
            try execute(#"DROP INDEX "\#(name)""#)
        }
        for (name, sql) in indexes where existing[name] != sql {
            try execute(sql)
        }
        // Statistics let SQLite pick the index that serves a query. Each table is sampled, not read whole, and only
        // when it has none or its size changed tenfold since, as SQLite advises as a connection opens.
        try execute("PRAGMA analysis_limit = 400")
        try execute("PRAGMA optimize = 0x10002")
    }

    /// Runs one SQL statement with `arguments` bound in order and returns its rows.
    ///
    /// Each argument binds as text when it is a `String`, an integer when it is an `Int64`, a real when it is a
    /// `Double`, a blob when it is `Data` and `NULL` when it is `nil`. Each
    /// column returns the same way: `Data` for a blob, `nil` for `NULL`, and a `String` of its text otherwise.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = []) throws(DatabaseError) -> [[(any Sendable)?]] {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw DatabaseError(code: code, handle: handle) }
        defer { sqlite3_finalize(statement) }
        for (index, argument) in arguments.enumerated() {
            let code = statement.bind(argument, at: Int32(index + 1))
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        }
        var rows: [[(any Sendable)?]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map { column -> (any Sendable)? in
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_NULL:
                        return nil
                    case SQLITE_BLOB:
                        // A zero-length blob has no bytes pointer, so its count decides.
                        let count = Int(sqlite3_column_bytes(statement, column))
                        return count == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, column), count: count)
                    default:
                        return String(cString: sqlite3_column_text(statement, column))
                    }
                })
            case SQLITE_DONE:
                return rows
            case let code:
                throw DatabaseError(code: code, handle: handle)
            }
        }
    }
}

extension Connection {
    /// Runs `body` inside one transaction that commits when it returns and rolls back when it throws.
    func transaction<Result>(_ body: (borrowing Connection) throws(DatabaseError) -> Result) throws(DatabaseError) -> Result {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body(self)
            try execute("COMMIT")
            return result
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }
}

private extension OpaquePointer {
    /// Binds `argument` to the statement's parameter at `index`, counted from 1, and returns SQLite's result code.
    func bind(_ argument: (any Sendable)?, at index: Int32) -> Int32 {
        switch argument {
        case nil:
            sqlite3_bind_null(self, index)
        case let text as String:
            sqlite3_bind_text(self, index, text, -1, SQLITE_TRANSIENT)
        case let integer as Int64:
            sqlite3_bind_int64(self, index, integer)
        case let number as Double:
            sqlite3_bind_double(self, index, number)
        case let data as Data where data.isEmpty:
            // A blob bound from an empty buffer would be `NULL`, so an empty blob binds as a zero-length one.
            sqlite3_bind_zeroblob(self, index, 0)
        case let data as Data:
            data.withUnsafeBytes { sqlite3_bind_blob(self, index, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        case let argument?:
            sqlite3_bind_text(self, index, "\(argument)", -1, SQLITE_TRANSIENT)
        }
    }
}

/// `SQLITE_TRANSIENT` is a C macro Swift cannot import. It tells SQLite to copy bound text.
private var SQLITE_TRANSIENT: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

/// A stored row's value and patch, as text.
struct Stored {
    let value: String?
    let patch: String?

    /// The current value, `null` for a deletion, or `nil` when the stored text is not a JSON object.
    var current: JSONRepresentation? {
        guard let value else { return .null }
        return JSONRepresentation(object: Data(value.utf8))
    }

    /// The value at the last sync, `null` when it never synced, or `nil` when it cannot be read.
    var synced: JSONRepresentation? {
        guard let current else { return nil }
        guard let patch else { return current }
        return JSONDifference(text: patch).flatMap { current.applying($0) }
    }
}

/// Each function takes the identifier's stored text as `key`.
extension Connection {
    func stored(_ key: String) throws(DatabaseError) -> Stored? {
        try execute(#"SELECT value, patch FROM "values" WHERE id = ?"#, [key])
            .first.map { Stored(value: $0[0] as? String, patch: $0[1] as? String) }
    }

    /// Stores `value` and `patch`, keeping any stored tag and clearing any error.
    func update(_ key: String, value: String?, patch: String?) throws(DatabaseError) {
        try execute(#"""
            INSERT INTO "values" (id, value, patch) VALUES (?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET value = excluded.value, patch = excluded.patch, error = NULL
            """#, [key, value, patch])
    }

    /// Stores `tag`, keeping any stored value and patch and clearing any error.
    func update(_ key: String, tag: Data?) throws(DatabaseError) {
        try execute(#"""
            INSERT INTO "values" (id, tag) VALUES (?, ?)
            ON CONFLICT (id) DO UPDATE SET tag = excluded.tag, error = NULL
            """#, [key, tag])
    }

    /// Stores `failure` in an existing row, changing nothing else, and returns whether the row held another.
    func update(_ key: String, failure: Data?) throws(DatabaseError) -> Bool {
        // The column kept its first name, `error`, so files written before keep working.
        !(try execute(#"UPDATE "values" SET error = ? WHERE id = ? AND error IS NOT ? RETURNING id"#, [failure, key, failure])).isEmpty
    }

    /// Stores `tag`, `value` and `patch`, clearing any error.
    func replace(_ key: String, tag: Data?, value: String?, patch: String?) throws(DatabaseError) {
        try execute(#"INSERT OR REPLACE INTO "values" (id, tag, value, patch) VALUES (?, ?, ?, ?)"#, [key, tag, value, patch])
    }

    func delete(_ key: String) throws(DatabaseError) {
        try execute(#"DELETE FROM "values" WHERE id = ?"#, [key])
    }
}

extension JSONRepresentation {
    /// The JSON `text` parses to, or `nil` when it is not valid JSON.
    init?(text: String) {
        self.init(data: Data(text.utf8))
    }

    /// The JSON `data` parses to, or `nil` when it is not valid JSON.
    init?(data: Data) {
        guard let value = try? JSONDecoder().decode(JSONRepresentation.self, from: data) else { return nil }
        self = value
    }

    /// The JSON object `data` parses to, or `nil` when it is not valid JSON or not an object.
    init?(object data: Data) {
        guard let value = JSONRepresentation(data: data), case .object = value else { return nil }
        self = value
    }

    /// The text stored for this value, with every object's keys sorted so equal values store the same text on every
    /// device: `NULL` for a deletion.
    var storedText: String? { self == .null ? nil : sortingKeys.description }

    /// This value with every object's keys sorted, at every depth.
    private var sortingKeys: JSONRepresentation {
        switch self {
        case .array(let elements): .array(elements.map(\.sortingKeys))
        case .object(let object): .object(object.map { (key: $0.key, value: $0.value.sortingKeys) }.sorted { $0.key < $1.key })
        default: self
        }
    }
}

extension JSONDifference {
    /// The difference `text` encodes, or `nil` when it cannot be read.
    init?(text: String) {
        guard let value = try? JSONDecoder().decode(JSONDifference.self, from: Data(text.utf8)) else { return nil }
        self = value
    }

    /// The difference encoded as JSON text with sorted keys, so equal differences store the same text, or `nil`
    /// when it is empty.
    var text: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard !isEmpty, let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
