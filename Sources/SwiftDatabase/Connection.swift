import CSQLite
import Foundation
import Versioning
#if canImport(os)
import os
#endif

/// Owns one `sqlite3` connection and closes it exactly once.
///
/// It is noncopyable, so the handle can never be duplicated or outlive its owner.
struct Connection: ~Copyable {
    let handle: OpaquePointer
    /// Each statement prepared so far, by its SQL, kept to run again. Preparing one reads the whole schema, every
    /// `@Indexed` property's index included, which costs more than most statements take to run.
    private let statements: UnsafeMutablePointer<[String: OpaquePointer]>
    /// How many of SQLite's counted writes were rolled back on purpose, as a context's drafts written in for one query,
    /// so `changes` leaves them out.
    var discarded: Int = 0
    /// `changes` when the statistics were last brought up to date, so a write that adds or changes many rows since,
    /// such as a first sync or a seed, refreshes them.
    var optimized: Int = 0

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
        statements = .allocate(capacity: 1)
        statements.initialize(to: [:])
    }

    /// How many rows this connection's statements have inserted, updated or deleted since it opened, which grows with
    /// every write and never goes back, so a count that is unchanged means nothing was written in between. Writes
    /// rolled back on purpose, as `discarded` counts them, are left out.
    var changes: Int { Int(sqlite3_total_changes64(handle)) - discarded }

    deinit {
        for statement in statements.pointee.values { sqlite3_finalize(statement) }
        // Statistics for what this connection wrote since they were last refreshed, as SQLite advises before closing.
        sqlite3_exec(handle, "PRAGMA optimize", nil, nil, nil)
        statements.deinitialize(count: 1)
        statements.deallocate()
        sqlite3_close_v2(handle)
    }
}

extension Connection {
    /// Turns on write-ahead logging, which lets most commits skip waiting for the disk,
    /// and creates the tables that hold every stored value and what is known of the server.
    ///
    /// `values` is keyed by `zone`, `owner` (`''` for the user's own zone), `type` and `id` (the id's JSON text), in that
    /// order, so a type in a zone, or one value, is a range of the key. `references` is keyed by `zone`, `owner` and the
    /// reference's id, with each end in columns of its own, `''` for an end held by no property, and indexes on each
    /// end. Every `@Indexed` property has an index of its own on `values`, which `Database.updateIndexes()` makes. An
    /// older file, which kept the whole address as one JSON `id` and a `patch` back to the base, moves over once here.
    ///
    /// The `SWIFT` collation compares text as Swift's `String` does, so `"é"` written as one scalar equals `"e"` with a
    /// combining accent, as it does in a `Predicate`. Each `JSONFilter.StringMethod` is a function of
    /// its name, such as `contains(value ->> '$.title', 'ab')`, which tests text with the method itself and is `0` for
    /// anything else, and `character_count` counts text's characters as `String.count` does.
    mutating func configure() throws(DatabaseError) {
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        // Each collation compares text as Swift does, so SQL filters and sorts exactly as Swift would: `SWIFT` with
        // `String`'s own `<` and `==`, the others with the `String.StandardComparator` a `SortDescriptor` names. The
        // context pointer numbers them from 1, since a C callback captures nothing. An index in a localized order is
        // named for the locale and system it was made on, so a device that changes either makes it again. Linux's
        // Foundation has no localized comparators, so there a sort by one runs in Swift.
        #if canImport(Darwin)
        let names: [String] = ["SWIFT", "LEXICAL", "LOCALIZED", "LOCALIZED_STANDARD"]
        #else
        let names: [String] = ["SWIFT", "LEXICAL"]
        #endif
        for (index, name) in names.enumerated() {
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
        // `Decimal`'s `<`, as -1, 0 or 1, from each side's text, such as a stored JSON number read with `->`, so prices
        // compare exactly as Swift compares them. `NULL` when either is missing or no number.
        let decimalCode: Int32 = sqlite3_create_function_v2(handle, "decimal_compare", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            var decimals: [Decimal] = []
            for index in 0..<2 {
                guard let arguments, sqlite3_value_type(arguments[index]) != SQLITE_NULL, let bytes = sqlite3_value_text(arguments[index]),
                      let decimal = Decimal(string: String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[index]))), as: UTF8.self),
                                            locale: Locale(identifier: "en_US_POSIX")) else {
                    return sqlite3_result_null(context)
                }
                decimals.append(decimal)
            }
            sqlite3_result_int(context, decimals[0] < decimals[1] ? -1 : decimals[0] == decimals[1] ? 0 : 1)
        }, nil, nil, nil)
        guard decimalCode == SQLITE_OK else { throw DatabaseError(code: decimalCode, handle: handle) }
        // `String.count`, which counts characters, where SQLite's `length()` counts scalars. `NULL` for anything else.
        let code: Int32 = sqlite3_create_function_v2(handle, "character_count", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let arguments, sqlite3_value_type(arguments[0]) == SQLITE_TEXT, let bytes = sqlite3_value_text(arguments[0]) else {
                return sqlite3_result_null(context)
            }
            let string: String = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[0]))), as: UTF8.self)
            sqlite3_result_int64(context, Int64(string.count))
        }, nil, nil, nil)
        guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        // A file from before the identity had columns of its own is moved over once, in one transaction.
        if try !execute(#"SELECT 1 FROM pragma_table_info('values') WHERE name = 'patch'"#).isEmpty {
            try transaction { (connection) throws(DatabaseError) in
                try connection.execute(#"DROP VIEW IF EXISTS "references""#)
                try connection.execute(#"ALTER TABLE "values" RENAME TO values_old"#)
                try connection.makeTables()
                try connection.moveOldValues()
                try connection.execute("DROP TABLE values_old")
            }
        } else {
            try makeTables()
        }
        try execute("CREATE TABLE IF NOT EXISTS sync (name TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT, WITHOUT ROWID")
    }

    /// Creates the tables of values and references, and the `snapshots` view, unless the file has them.
    ///
    /// Each row's address is its own columns: the zone's name, its owner, or `""` for the user's own zone, the type's
    /// name, and the id as canonical JSON text, such as `1` or `"n1"`, so values of one type in one zone are stored
    /// together. A reference is stored apart, its two ends and timestamp in columns, under the type `Reference`.
    ///
    /// - `value`: the value as JSON, or `NULL` for a deletion not yet sent. A reference's is its `timestamp`.
    /// - `base`: what the server holds when that differs from `value`, as JSON: `null` when it holds nothing, as for a
    ///   value never synced. `NULL` when in sync, so a row with a `base` is pending. A reference's is its timestamp.
    /// - `tag`: the server's `Tag` for the last synced value, encoded as JSON, or `NULL` when it has none.
    /// - `error`: the server's last refusal, encoded as JSON, cleared by any other write.
    /// - `modified`: when the value last changed, as seconds since 1970.
    ///
    /// The `snapshots` view reads both tables as rows of one shape, a reference's columns as its JSON, for whatever
    /// reads every row alike, such as a session finding what is pending.
    private func makeTables() throws(DatabaseError) {
        try execute(#"""
            CREATE TABLE IF NOT EXISTS "values" (
                zone TEXT NOT NULL, owner TEXT NOT NULL, type TEXT NOT NULL, id TEXT NOT NULL,
                value TEXT, base TEXT, tag BLOB, error BLOB, modified REAL,
                PRIMARY KEY (zone, owner, type, id)
            ) STRICT, WITHOUT ROWID
            """#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_pending ON "values" (zone, owner, type, id) WHERE base IS NOT NULL"#)
        try execute(#"""
            CREATE TABLE IF NOT EXISTS "references" (
                zone TEXT NOT NULL, owner TEXT NOT NULL, id TEXT NOT NULL,
                source_type TEXT NOT NULL, source_path TEXT NOT NULL, source_id TEXT NOT NULL,
                target_type TEXT NOT NULL, target_path TEXT NOT NULL, target_id TEXT NOT NULL,
                timestamp TEXT, base TEXT, tag BLOB, error BLOB, modified REAL,
                PRIMARY KEY (zone, owner, id)
            ) STRICT, WITHOUT ROWID
            """#)
        // Each end is found by its value, whichever property holds it, as reading a value's references asks.
        try execute(#"CREATE INDEX IF NOT EXISTS references_source ON "references" (zone, owner, source_type, source_id) WHERE timestamp IS NOT NULL"#)
        try execute(#"CREATE INDEX IF NOT EXISTS references_target ON "references" (zone, owner, target_type, target_id) WHERE timestamp IS NOT NULL"#)
        try execute(#"CREATE INDEX IF NOT EXISTS references_pending ON "references" (zone, owner, id) WHERE base IS NOT NULL"#)
        // Made again each time, so a file keeps the view as this version reads it.
        try execute("DROP VIEW IF EXISTS snapshots")
        try execute(#"""
            CREATE VIEW snapshots AS
            SELECT zone, owner, type, id, value, base, tag, error, modified FROM "values"
            UNION ALL
            SELECT zone, owner, 'Reference', id,
                CASE WHEN timestamp IS NULL THEN NULL ELSE \#(Self.referenceJSON(timestamp: "timestamp")) END,
                CASE WHEN base IS NULL OR base = 'null' THEN base ELSE \#(Self.referenceJSON(timestamp: "base ->> '$'")) END,
                tag, error, modified
            FROM "references"
            """#)
    }

    /// The SQL building a row of `references` as `Relationship.Reference` encodes it, keys sorted, with the timestamp
    /// `timestamp` reads, and no `path` for an end without a property.
    private static func referenceJSON(timestamp: String) -> String {
        func end(_ name: String) -> String {
            "CASE WHEN \(name)_path = '' THEN json_object('id', \(name)_id, 'type', \(name)_type) "
                + "ELSE json_object('id', \(name)_id, 'path', \(name)_path, 'type', \(name)_type) END"
        }
        return "json_object('id', id ->> '$', 'source', \(end("source")), 'target', \(end("target")), 'timestamp', \(timestamp))"
    }

    /// Runs one SQL statement with `arguments` bound in order and returns its rows.
    ///
    /// Each argument binds as text when it is a `String`, an integer when it is an `Int64`, a real when it is a
    /// `Double`, a blob when it is `Data` and `NULL` when it is `nil`. Each
    /// column returns the same way: `Data` for a blob, `nil` for `NULL`, and a `String` of its text otherwise.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = []) throws(DatabaseError) -> [[(any Sendable)?]] {
        let statement: OpaquePointer
        if let prepared: OpaquePointer = statements.pointee[sql] {
            statement = prepared
        } else {
            var prepared: OpaquePointer?
            let code = sqlite3_prepare_v2(handle, sql, -1, &prepared, nil)
            guard code == SQLITE_OK, let prepared else { throw DatabaseError(code: code, handle: handle) }
            // Queries an app builds as it runs, such as each predicate's, could add up, so the cache starts over.
            if statements.pointee.count >= 256 {
                for statement in statements.pointee.values { sqlite3_finalize(statement) }
                statements.pointee.removeAll()
            }
            statements.pointee[sql] = prepared
            statement = prepared
        }
        // Ready to run again, holding no lock and no argument, however this run ends.
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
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
    ///
    /// Once 500 rows or more have changed since the statistics were last refreshed, `PRAGMA optimize` refreshes those
    /// of each table whose size changed enough to matter. Without them SQLite prefers the primary key's range of a
    /// type to an `@Indexed` property's index, so an equality on a seeded table scanned every value of the type.
    mutating func transaction<Result>(_ body: (borrowing Connection) throws(DatabaseError) -> Result) throws(DatabaseError) -> Result {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body(self)
            try execute("COMMIT")
            if changes - optimized >= 500 {
                // Only a faster plan depends on it, so a failure is no reason to report a committed write as failed.
                _ = try? execute("PRAGMA optimize = 0x10002")
                optimized = changes
            }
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

/// A stored row's address, as its columns hold it: its zone's name, the zone's owner, or `""` for the user's own zone,
/// its type's name, and its id as canonical JSON text, such as `1` or `"n1"`.
typealias Key = (zone: String, owner: String, type: String, id: String)

/// A stored row's value and base, as text, and when its value was last modified.
struct Stored {
    let value: String?
    let base: String?
    var modified: Date? = nil

    /// The current value, `null` for a deletion, or `nil` when the stored text is not a JSON object.
    var current: JSONRepresentation? {
        guard let value else { return .null }
        return JSONRepresentation(object: Data(value.utf8))
    }

    /// The value at the last sync, `null` when it never synced, or `nil` when it cannot be read, as a base that is
    /// neither an object nor `null`.
    var synced: JSONRepresentation? {
        guard let base else { return current }
        switch JSONRepresentation(text: base) {
        case let value? where value == .null: return value
        case let value?: if case .object = value { return value } else { return nil }
        case nil: return nil
        }
    }
}

/// Each function takes the row's address. A `Reference` is stored in `references`, its JSON taken apart into columns,
/// and everything else in `values`.
extension Connection {
    func stored(_ key: Key) throws(DatabaseError) -> Stored? {
        // A value is read from its own table, without the view's work of building each reference's JSON.
        let table: String = key.type == Self.referenceType ? "snapshots" : #""values""#
        return try execute(#"SELECT value, base, modified FROM \#(table) WHERE zone = ? AND owner = ? AND type = ? AND id = ?"#, [key.zone, key.owner, key.type, key.id])
            .first.map { Stored(value: $0[0] as? String, base: $0[1] as? String, modified: Date(stored: $0[2])) }
    }

    /// Stores `value`, `base` and `modified`, keeping any stored tag and clearing any error.
    func update(_ key: Key, value: String?, base: String?, modified: Date?) throws(DatabaseError) {
        guard key.type == Self.referenceType else {
            try execute(#"""
                INSERT INTO "values" (zone, owner, type, id, value, base, modified) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT DO UPDATE SET value = excluded.value, base = excluded.base, modified = excluded.modified, error = NULL
                """#, [key.zone, key.owner, key.type, key.id, value, base, modified?.timeIntervalSince1970])
            return
        }
        guard let columns = try referenceColumns(key, value: value, base: base) else { return }
        try execute(#"""
            INSERT INTO "references" (zone, owner, id, source_type, source_path, source_id, target_type, target_path, target_id, timestamp, base, modified)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT DO UPDATE SET timestamp = excluded.timestamp, base = excluded.base, modified = excluded.modified, error = NULL
            """#, [key.zone, key.owner, key.id] + columns + [modified?.timeIntervalSince1970])
    }

    /// Whether the reference `key` is saved and not removed, read from its own table.
    func holds(_ key: Key) throws(DatabaseError) -> Bool {
        !(try execute(#"SELECT 1 FROM "references" WHERE zone = ? AND owner = ? AND id = ? AND timestamp IS NOT NULL"#, [key.zone, key.owner, key.id])).isEmpty
    }

    /// Stores `reference` as added at `key`, pending against what the server has: its base where a removal kept one,
    /// else none, and clearing any error. It is written as its columns, never as JSON, which is how an app adds most
    /// references.
    func update(_ key: Key, adding reference: Relationship.Reference, modified: Date) throws(DatabaseError) {
        try execute(#"""
            INSERT INTO "references" (zone, owner, id, source_type, source_path, source_id, target_type, target_path, target_id, timestamp, base, modified)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'null', ?)
            ON CONFLICT DO UPDATE SET timestamp = excluded.timestamp, base = COALESCE("references".base, 'null'), modified = excluded.modified, error = NULL
            """#, [key.zone, key.owner, key.id, reference.source.type, reference.source.path ?? "", reference.source.id,
                   reference.target.type, reference.target.path ?? "", reference.target.id, reference.timestamp.rawValue.uuidString,
                   modified.timeIntervalSince1970])
    }

    /// Stores `tag`, keeping any stored value and base and clearing any error. A reference without a row has no ends
    /// to store it with, so it is left out.
    func update(_ key: Key, tag: Data?) throws(DatabaseError) {
        if key.type == Self.referenceType {
            try execute(#"UPDATE "references" SET tag = ?, error = NULL WHERE zone = ? AND owner = ? AND id = ?"#, [tag, key.zone, key.owner, key.id])
        } else {
            try execute(#"""
                INSERT INTO "values" (zone, owner, type, id, tag) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT DO UPDATE SET tag = excluded.tag, error = NULL
                """#, [key.zone, key.owner, key.type, key.id, tag])
        }
    }

    /// Stores `failure` in an existing row, changing nothing else, and returns whether the row held another.
    func update(_ key: Key, failure: Data?) throws(DatabaseError) -> Bool {
        // The column kept its first name, `error`, so files written before keep working.
        if key.type == Self.referenceType {
            return !(try execute(#"UPDATE "references" SET error = ? WHERE zone = ? AND owner = ? AND id = ? AND error IS NOT ? RETURNING id"#,
                                 [failure, key.zone, key.owner, key.id, failure])).isEmpty
        }
        return !(try execute(#"UPDATE "values" SET error = ? WHERE zone = ? AND owner = ? AND type = ? AND id = ? AND error IS NOT ? RETURNING id"#,
                             [failure, key.zone, key.owner, key.type, key.id, failure])).isEmpty
    }

    /// Stores `tag`, `value`, `base` and `modified`, clearing any error.
    func replace(_ key: Key, tag: Data?, value: String?, base: String?, modified: Date?) throws(DatabaseError) {
        guard key.type == Self.referenceType else {
            try execute(#"INSERT OR REPLACE INTO "values" (zone, owner, type, id, tag, value, base, modified) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"#,
                        [key.zone, key.owner, key.type, key.id, tag, value, base, modified?.timeIntervalSince1970])
            return
        }
        guard let columns = try referenceColumns(key, value: value, base: base) else { return }
        try execute(#"""
            INSERT OR REPLACE INTO "references" (zone, owner, id, source_type, source_path, source_id, target_type, target_path, target_id, timestamp, base, tag, modified)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """#, [key.zone, key.owner, key.id] + columns + [tag, modified?.timeIntervalSince1970])
    }

    func delete(_ key: Key) throws(DatabaseError) {
        if key.type == Self.referenceType {
            try execute(#"DELETE FROM "references" WHERE zone = ? AND owner = ? AND id = ?"#, [key.zone, key.owner, key.id])
        } else {
            try execute(#"DELETE FROM "values" WHERE zone = ? AND owner = ? AND type = ? AND id = ?"#, [key.zone, key.owner, key.type, key.id])
        }
    }

    /// The type name a reference is stored under.
    static var referenceType: String { String(describing: Relationship.Reference.self) }

    /// The columns of the reference `value` and `base`, the JSON of a `Relationship.Reference` or of a removal, in
    /// the order `references` lists them from `source_type` to `base`: both ends, then the timestamp of `value` and
    /// the timestamp of `base`, as JSON. The ends are read from `value`, or else from `base`, or else from the row
    /// already stored, and `nil` when there is neither, which is logged.
    private func referenceColumns(_ key: Key, value: String?, base: String?) throws(DatabaseError) -> [(any Sendable)?]? {
        let decoder = JSONDecoder()
        let read: (String?) -> Relationship.Reference? = { text in
            text.flatMap { try? decoder.decode(Relationship.Reference.self, from: Data($0.utf8)) }
        }
        let ours: Relationship.Reference? = read(value), theirs: Relationship.Reference? = read(base)
        if value != nil, ours == nil { Self.log("\(key.id) unreadable reference, not stored") }
        let baseTimestamp: String? = base == nil ? nil : theirs.map { JSONRepresentation(identifier: $0.timestamp).text } ?? "null"
        if let reference = ours ?? theirs {
            return [reference.source.type, reference.source.path ?? "", reference.source.id,
                    reference.target.type, reference.target.path ?? "", reference.target.id,
                    ours.map { $0.timestamp.rawValue.uuidString }, baseTimestamp]
        }
        guard let ends = try execute(#"SELECT source_type, source_path, source_id, target_type, target_path, target_id FROM "references" WHERE zone = ? AND owner = ? AND id = ?"#,
                                     [key.zone, key.owner, key.id]).first else {
            Self.log("\(key.id) reference removed without its ends, not stored")
            return nil
        }
        return ends + [nil, baseTimestamp]
    }

    /// Moves every row of `values_old`, a file's table from before each row's address had columns of its own, into
    /// `values` and `references`. The address was one JSON object of `type`, `id` and `zone`, where a version before
    /// zones wrote none, which reads as `Zone.default`. The pending patch becomes the base it led back to.
    fileprivate func moveOldValues() throws(DatabaseError) {
        // Files from before a column was added lack it, and read it as `NULL`.
        let names: Set<String> = Set(try execute("SELECT name FROM pragma_table_info('values_old')").compactMap { $0[0] as? String })
        let selected: String = ["id", "value", "patch", "tag", "error", "modified"].map { names.contains($0) ? $0 : "NULL" }.joined(separator: ", ")
        for columns in try execute("SELECT \(selected) FROM values_old") {
            guard let text = columns[0] as? String, case .object(let address)? = JSONRepresentation(text: text),
                  let typeValue = address.first(where: { $0.key == "type" })?.value, case .string(let type) = typeValue,
                  let id = address.first(where: { $0.key == "id" })?.value else {
                Self.log("\(columns[0] as? String ?? "?") unreadable identifier, left out")
                continue
            }
            let zone: Zone = address.first(where: { $0.key == "zone" }).flatMap { try? $0.value.decode(Zone.self) } ?? .default
            let value: String? = columns[1] as? String
            var base: String? = nil
            if let patch = columns[2] as? String {
                let stored: Stored = Stored(value: value, base: nil)
                guard let current = stored.current, let difference = JSONDifference(text: patch), let synced = current.applying(difference) else {
                    Self.log("\(text) unreadable local changes, left out")
                    continue
                }
                base = synced == .null ? "null" : synced.storedText
            }
            let key: Key = (zone.name, zone.owner ?? "", type, id.text)
            // A value a version before zones wrote yields to one already in the default zone.
            if try stored(key) != nil { continue }
            try replace(key, tag: columns[3] as? Data, value: value, base: base, modified: Date(stored: columns[5]))
            if let failure = columns[4] as? Data { _ = try update(key, failure: failure) }
        }
    }

    /// Reports a problem the connection found, as `Database.log(_:)` does, on its own since it has no database.
    static func log(_ text: String) {
        #if canImport(os)
        logger.debug("\(text, privacy: .public)")
        #else
        FileHandle.standardError.write(Data((text + "\n").utf8))
        #endif
    }
}

extension JSONRepresentation {
    /// The JSON `text` parses to, or `nil` when it is not valid JSON.
    ///
    /// Most ids, and the ids at each end of a reference, are a whole number or a string without escapes, which are
    /// read here directly, as the decoder would read them. A `JSONDecoder` costs about 16 µs for each, more than the
    /// query that found them, so a fetch of 50 values spent two thirds of its time here. Anything else is decoded.
    init?(text: String) {
        let utf8: String.UTF8View = text.utf8
        let quote: UInt8 = UInt8(ascii: "\"")
        if utf8.count >= 2, utf8.first == quote, utf8.last == quote {
            let inner: Substring.UTF8View = text.utf8.dropFirst().dropLast()
            // An escape, a bare quote or a control character needs the decoder, which unescapes or refuses it.
            if !inner.contains(where: { $0 == UInt8(ascii: "\\") || $0 == quote || $0 < 0x20 }) {
                self = .string(String(decoding: inner, as: UTF8.self))
                return
            }
        } else if let number = Int64(text), String(number) == text {
            // Only the canonical spelling, as the decoder writes it back, so `-0`, `+1` and `01` are decoded.
            self = .number(text)
            return
        }
        self.init(data: Data(utf8))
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

    /// The text stored as a row's base for this value, what the server holds: `null` when it holds nothing.
    var baseText: String { sortingKeys.description }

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

extension Date {
    /// The date a `modified` column holds, as seconds since 1970, or `nil` for `NULL`.
    init?(stored column: (any Sendable)?) {
        guard let text = column as? String, let seconds = Double(text) else { return nil }
        self.init(timeIntervalSince1970: seconds)
    }
}
