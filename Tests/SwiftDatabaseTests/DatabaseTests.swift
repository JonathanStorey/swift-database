import CSQLite
import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// Versions of one type. Each is named `Item`, so they share a schema name.
enum V1 { struct Item: Codable { var name: String } }
enum V2 { struct Item: Codable { var name: Int } }

struct DatabaseTests {
    let url = URL.temporaryDirectory.appending(components: UUID().uuidString, "test.sqlite")

    @Test func opensInMemory() throws {
        let database = try Database(url: nil)
        try database.execute("CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT)")
        try database.execute("INSERT INTO item (name) VALUES (?)", ["first"])
        #expect(try database.execute("SELECT name FROM item") == [["first"]])
    }

    @Test func reportsSQLErrors() throws {
        let database = try Database(url: nil)
        let error = #expect(throws: Database.Error.self) {
            try database.execute("NOT VALID SQL")
        }
        #expect(error?.code == SQLITE_ERROR)
        #expect(error?.message.isEmpty == false)
    }

    @Test func reportsOpenErrors() {
        let error = #expect(throws: Database.Error.self) {
            try Database(url: URL(filePath: "/dev/null/test.sqlite"))
        }
        #expect(error?.code == SQLITE_CANTOPEN)
    }

    @Test func createsMissingFolders() throws {
        _ = try Database(url: url)
        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func registersTypesFromVariadicAndArray() throws {
        let variadic = try Database(for: V1.Item.self, url: nil)
        let array = try Database(for: [V1.Item.self], url: nil)
        #expect(variadic.schemas.keys.sorted() == ["Item"])
        #expect(array.schemas == variadic.schemas)
    }

    @Test func createsValuesTable() throws {
        let database = try Database(url: nil)
        let columns = try database.execute(#"SELECT name FROM pragma_table_info('values') ORDER BY cid"#)
        #expect(columns == [["type"], ["partition"], ["key"], ["tag"], ["value"], ["pending"]])
    }

    @Test func keepsSchemasInMemoryOnly() throws {
        _ = try Database(for: V1.Item.self, url: url)
        let database = try Database(for: V2.Item.self, url: url)
        #expect(database.schemas["Item"] == (try JSONSchema(for: V2.Item.self)))
        #expect(try database.execute("SELECT name FROM sqlite_schema WHERE name = '_schemas'").isEmpty)
    }
}
