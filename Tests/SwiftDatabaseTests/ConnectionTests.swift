import Foundation
import Synchronization
@testable import SwiftDatabase
import Testing

/// Statements kept prepared between runs.
struct ConnectionTests {
    @Test func aStatementThatFailedRunsAgain() throws {
        let connection = try Connection(path: ":memory:")
        try connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
        let insert: String = "INSERT INTO t (id) VALUES (?)"
        try connection.execute(insert, [Int64(1)])
        #expect(throws: DatabaseError.self) { try connection.execute(insert, [Int64(1)]) }
        try connection.execute(insert, [Int64(2)])
        #expect(try connection.execute("SELECT count(*) FROM t").first?.first as? String == "2")
    }

    @Test func aStatementLeftUnreadReleasesTheTable() throws {
        let connection = try Connection(path: ":memory:")
        try connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
        try connection.execute("INSERT INTO t (id) VALUES (1), (2)")
        _ = try connection.execute("SELECT id FROM t")
        // A statement still reading would refuse this.
        try connection.execute("DROP TABLE t")
        try connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
        #expect(try connection.execute("SELECT id FROM t").isEmpty, "A kept statement reads the table made again.")
    }

    @Test func aWriteWaitsForAnotherConnectionsLock() throws {
        let path: String = URL.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite").path(percentEncoded: false)
        let other = try Connection(path: path)
        try other.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
        try other.execute("BEGIN IMMEDIATE")
        try other.execute("INSERT INTO t (id) VALUES (1)")
        let written = DispatchSemaphore(value: 0)
        let succeeded = Mutex(false)
        Thread.detachNewThread {
            if let connection = try? Connection(path: path), (try? connection.execute("INSERT INTO t (id) VALUES (2)")) != nil {
                succeeded.withLock { $0 = true }
            }
            written.signal()
        }
        Thread.sleep(forTimeInterval: 0.3)
        try other.execute("COMMIT")
        written.wait()
        #expect(succeeded.withLock { $0 }, "Waited for the lock rather than failing with SQLITE_BUSY.")
        #expect(try other.execute("SELECT count(*) FROM t").first?.first as? String == "2")
    }

    @Test func manyDifferentStatementsStillRun() throws {
        let connection = try Connection(path: ":memory:")
        let first: String = "SELECT 0"
        #expect(try connection.execute(first).first?.first as? String == "0")
        for number in 1...300 {
            #expect(try connection.execute("SELECT \(number)").first?.first as? String == "\(number)")
        }
        #expect(try connection.execute(first).first?.first as? String == "0")
    }
}
