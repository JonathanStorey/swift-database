import CSQLite

/// Owns one `sqlite3` connection and closes it exactly once.
///
/// It is noncopyable, so the handle can never be duplicated or outlive its owner.
struct Connection: ~Copyable {
    let handle: OpaquePointer

    init(path: String) throws(Database.Error) {
        var handle: OpaquePointer?
        // The owning `Mutex` already serializes access, so SQLite's own mutex is unnecessary.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let error = Database.Error(code: code, handle: handle)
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
    /// and creates the table that holds every stored value.
    ///
    /// - `type`: the registered type's name.
    /// - `key`: the primary key, usually the value's `id`.
    /// - `partition`: an optional app-defined grouping, such as a folder or a server zone, indexed only where present.
    /// - `tag`: optional opaque bytes, such as an eTag or sync metadata.
    /// - `value`: the value encoded as JSON, or `NULL` for a deleted value whose deletion has not synced yet.
    /// - `pending`: the `JSONDifference` from the last synced value, or `NULL` when in sync.
    func configure() throws(Database.Error) {
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS "values" (
                type TEXT NOT NULL,
                key ANY NOT NULL,
                partition TEXT,
                tag BLOB,
                value TEXT,
                pending TEXT,
                PRIMARY KEY (type, key)
            ) STRICT, WITHOUT ROWID
            """)
        try execute(#"CREATE INDEX IF NOT EXISTS values_partition ON "values" (type, partition) WHERE partition IS NOT NULL"#)
        try execute(#"CREATE INDEX IF NOT EXISTS values_pending ON "values" (type) WHERE pending IS NOT NULL"#)
    }

    /// Runs one SQL statement with `arguments` bound in order and returns its rows as text.
    @discardableResult
    func execute(_ sql: String, _ arguments: [String] = []) throws(Database.Error) -> [[String?]] {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw Database.Error(code: code, handle: handle) }
        defer { sqlite3_finalize(statement) }
        for (index, argument) in arguments.enumerated() {
            let code = sqlite3_bind_text(statement, Int32(index + 1), argument, -1, SQLITE_TRANSIENT)
            guard code == SQLITE_OK else { throw Database.Error(code: code, handle: handle) }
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
                throw Database.Error(code: code, handle: handle)
            }
        }
    }
}

/// `SQLITE_TRANSIENT` is a C macro Swift cannot import. It tells SQLite to copy bound text.
private var SQLITE_TRANSIENT: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }
