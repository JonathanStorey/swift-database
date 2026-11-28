import CSQLite
import Foundation
import Versioning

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
    /// Turns on write-ahead logging, which lets most commits skip waiting for the disk.
    func configure() throws(Database.Error) {
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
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

    /// Records the schema of each type and returns them keyed by type name.
    ///
    /// Every schema ever stored for a type is kept, and the current one must be able to read all of them.
    func register(_ types: [any Codable.Type]) throws(Database.Error) -> [String: JSONSchema] {
        try execute("CREATE TABLE IF NOT EXISTS _schemas (name TEXT NOT NULL, id TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY (name, id))")
        var schemas: [String: JSONSchema] = [:]
        for type in types {
            let name = String(describing: type)
            let schema = try JSONSchema(registering: type)
            for row in try execute("SELECT json FROM _schemas WHERE name = ?", [name]) {
                guard try schema.isSuperset(of: JSONSchema(stored: row[0] ?? "")) else {
                    throw Database.Error(code: SQLITE_SCHEMA, message: "\(name) can no longer decode data saved by an earlier version of the type.")
                }
            }
            try execute("INSERT OR IGNORE INTO _schemas (name, id, json) VALUES (?, ?, ?)", [name, schema.id.uuidString, schema.description])
            schemas[name] = schema
        }
        return schemas
    }
}

/// `SQLITE_TRANSIENT` is a C macro Swift cannot import. It tells SQLite to copy bound text.
private var SQLITE_TRANSIENT: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

private extension JSONSchema {
    init(registering type: any Codable.Type) throws(Database.Error) {
        do { self = try JSONSchema(for: type) } catch {
            throw Database.Error(code: SQLITE_MISUSE, message: "Cannot describe \(type): \(error)")
        }
    }

    init(stored json: String) throws(Database.Error) {
        do { self = try JSONDecoder().decode(JSONSchema.self, from: Data(json.utf8)) } catch {
            throw Database.Error(code: SQLITE_CORRUPT, message: "Cannot read a stored schema: \(error)")
        }
    }
}
