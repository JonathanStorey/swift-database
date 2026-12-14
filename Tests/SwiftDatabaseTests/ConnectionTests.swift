import Foundation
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

    @Test func manyDifferentStatementsStillRun() throws {
        let connection = try Connection(path: ":memory:")
        let first: String = "SELECT 0"
        #expect(try connection.execute(first).first?.first as? String == "0")
        for number in 1...300 {
            #expect(try connection.execute("SELECT \(number)").first?.first as? String == "\(number)")
        }
        #expect(try connection.execute(first).first?.first as? String == "0")
    }

    @Test func anIDIsReadWithoutTheDecoderExactlyAsTheDecoderReadsIt() {
        let texts: [String] = [
            "0", "42", "-7", "9223372036854775807", "-9223372036854775808", "9223372036854775808", "-0", "01", "+1", "1.5", "1e3",
            #""""#, #""abc""#, #""é""#, "\"e\u{301}\"", #""a\"b""#, #""a\\b""#, #""\u00e9""#, "\"tab\there\"", #""a"b""#, #"""#,
            "true", "null", "[1]", #"{"a":1}"#, "", "abc",
        ]
        for text in texts {
            #expect(JSONRepresentation(text: text) == JSONRepresentation(data: Data(text.utf8)), "\(text)")
        }
    }
}
