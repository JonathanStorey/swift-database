import CSQLite

/// Owns one `sqlite3` connection and closes it exactly once.
///
/// It is noncopyable, so the handle can never be duplicated or outlive its owner.
struct Connection: ~Copyable {
    let handle: OpaquePointer

    init(path: String) throws(Database.Error) {
        var handle: OpaquePointer?
        // The owning actor already serializes access, so SQLite's own mutex is unnecessary.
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
    func execute(_ sql: String) throws(Database.Error) {
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &message)
        defer { sqlite3_free(message) }
        guard code == SQLITE_OK else {
            throw message.map { Database.Error(code: code, message: String(cString: $0)) }
                ?? Database.Error(code: code, handle: handle)
        }
    }
}
