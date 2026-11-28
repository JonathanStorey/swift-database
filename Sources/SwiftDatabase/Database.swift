import CSQLite
import Versioning

/// A SQLite database that stores Swift values.
///
/// `Database` is an actor, so every statement runs one at a time on the actor's executor
/// and the underlying connection is never shared across threads.
public actor Database {
    let connection: Connection

    /// Opens the database file at `path`, creating it if it does not exist.
    public init(path: String) throws(Error) {
        connection = try Connection(path: path)
    }

    /// Opens a private database that lives in memory and disappears when the actor is released.
    public init() throws(Error) {
        try self.init(path: ":memory:")
    }
}

extension Database {
    /// An error reported by SQLite.
    public struct Error: Swift.Error {
        /// The SQLite result code, such as `SQLITE_CANTOPEN`.
        public let code: Int32
        /// SQLite's description of the failure.
        public let message: String
    }

    /// Runs one or more SQL statements that return no rows.
    func execute(_ sql: String) throws(Error) {
        try connection.execute(sql)
    }
}

extension Database.Error {
    /// Reads the message for `code` from `handle`, or SQLite's generic text when there is no connection.
    init(code: Int32, handle: OpaquePointer?) {
        let text: UnsafePointer<CChar>? = if let handle { sqlite3_errmsg(handle) } else { sqlite3_errstr(code) }
        self.init(code: code, message: text.map { String(cString: $0) } ?? "")
    }
}
