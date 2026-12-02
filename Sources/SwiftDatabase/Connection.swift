import CSQLite
import Foundation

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
    /// - `revert`: the `JSONDifference` that takes `value` back to the last synced value, or `NULL` when in sync.
    /// - `tag`: optional opaque bytes, such as an eTag or sync metadata.
    /// - `error`: optional opaque bytes the server saved about its last refusal, cleared by any other write.
    ///
    /// The identifier's `type` and `zone` are indexed, so a query on either reads only what it needs.
    func configure() throws(DatabaseError) {
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        try execute(#"CREATE TABLE IF NOT EXISTS "values" (id TEXT PRIMARY KEY, value TEXT, revert TEXT, tag BLOB, error BLOB) STRICT, WITHOUT ROWID"#)
        // A file made before the `error` column gains it.
        if try execute(#"SELECT 1 FROM pragma_table_info('values') WHERE name = 'error'"#).isEmpty {
            try execute(#"ALTER TABLE "values" ADD COLUMN error BLOB"#)
        }
        try execute(#"CREATE INDEX IF NOT EXISTS values_type ON "values" (id ->> '$.type')"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_zone ON "values" (id -> '$.zone')"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_pending ON "values" (id) WHERE revert IS NOT NULL"#)
        // What is known of the server: `token`, encoded as JSON, and `account`, the account last synced.
        try execute("CREATE TABLE IF NOT EXISTS sync (name TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT, WITHOUT ROWID")
    }

    /// Runs one SQL statement with `arguments` bound in order and returns its rows as text.
    ///
    /// Each argument binds as text when it is a `String`, a blob when it is `Data` and `NULL` when it is `nil`.
    @discardableResult
    func execute(_ sql: String, _ arguments: [(any Sendable)?] = []) throws(DatabaseError) -> [[String?]] {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw DatabaseError(code: code, handle: handle) }
        defer { sqlite3_finalize(statement) }
        for (index, argument) in arguments.enumerated() {
            let code = statement.bind(argument, at: Int32(index + 1))
            guard code == SQLITE_OK else { throw DatabaseError(code: code, handle: handle) }
        }
        var rows: [[String?]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) }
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
