import CSQLite
import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// Versions of one type. Each is named `Item`, so they share a schema name.
enum V1 { struct Item: Codable { var name: String } }
enum V2 { struct Item: Codable { var name: Int } }

struct DatabaseTests {
    let url = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database")

    @Test func opensInMemory() throws {
        let database = try Database(store: .inMemory)
        try database.execute("CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT)")
        try database.execute("INSERT INTO item (name) VALUES (?)", ["first"])
        #expect(try database.execute("SELECT name FROM item") == [["first"]])
    }

    @Test func reportsSQLErrors() throws {
        let database = try Database(store: .inMemory)
        let error = #expect(throws: Database.Error.self) {
            try database.execute("NOT VALID SQL")
        }
        #expect(error?.code == SQLITE_ERROR)
        #expect(error?.message.isEmpty == false)
    }

    @Test func reportsOpenErrors() {
        let error = #expect(throws: Database.Error.self) {
            try Database(store: .folder(URL(filePath: "/dev/null/Database")))
        }
        #expect(error?.code == SQLITE_CANTOPEN)
    }

    @Test func createsMissingFolders() throws {
        _ = try Database(store: .folder(url))
        #expect(FileManager.default.fileExists(atPath: url.appending(component: "_default.sqlite").path(percentEncoded: false)))
    }

    @Test func registersTypesFromVariadicAndArray() throws {
        let variadic = try Database(for: V1.Item.self, store: .inMemory)
        let array = try Database(for: [V1.Item.self], store: .inMemory)
        #expect(variadic.schemas.keys.sorted() == ["Item"])
        #expect(array.schemas == variadic.schemas)
    }

    @Test func createsValuesTable() throws {
        let database = try Database(store: .inMemory)
        let columns = try database.execute(#"SELECT name FROM pragma_table_info('values') ORDER BY cid"#)
        #expect(columns == [["type"], ["key"], ["tag"], ["value"], ["revert"]])
    }

    @Test func keepsSchemasInMemoryOnly() throws {
        _ = try Database(for: V1.Item.self, store: .folder(url))
        let database = try Database(for: V2.Item.self, store: .folder(url))
        #expect(database.schemas["Item"] == (try JSONSchema(for: V2.Item.self)))
        #expect(try database.execute("SELECT name FROM sqlite_schema WHERE name = '_schemas'").isEmpty)
    }

    @Test func keepsEachPartitionInItsOwnFile() throws {
        let database = try Database(store: .folder(url))
        try database.save([.insert(Item(id: "1"), in: "work")])
        #expect(FileManager.default.fileExists(atPath: url.appending(component: "work.sqlite").path(percentEncoded: false)))
        #expect(try database.execute(#"SELECT key FROM "values""#, in: "work") == [["1"]])
        #expect(try database.execute(#"SELECT key FROM "values""#).isEmpty)
    }

    @Test func findsPartitionsOnDiskWhenReopened() throws {
        try Database(store: .folder(url)).save([.insert(Item(id: "1"), in: "work"), .insert(Item(id: "2"))])
        let changes = try Database(store: .folder(url)).pendingChanges()
        #expect(changes.map(\.row.id.partition).sorted { ($0 ?? "") < ($1 ?? "") } == [nil, "work"])
    }

    @Test func removalsAloneCreateNoFile() throws {
        let database = try Database(store: .folder(url))
        try database.save([.remove(Item(id: "1"), in: "work")])
        try database.save(server: [.remove(type: "Item", key: "1", in: "home")])
        #expect(!FileManager.default.fileExists(atPath: url.appending(component: "work.sqlite").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: url.appending(component: "home.sqlite").path(percentEncoded: false)))
    }

    @Test func checksPartitionNames() {
        let valid = ["work", "zone-1", "a_b", String(repeating: "a", count: 100)]
        let invalid = ["", "_default", "Work", "zone a", "zone/a", "é", String(repeating: "a", count: 101)]
        #expect(valid.filter { !$0.isPartitionName }.isEmpty)
        #expect(invalid.filter { $0.isPartitionName }.isEmpty)
    }
}

private struct Item: Codable, Identifiable {
    var id: String
}
