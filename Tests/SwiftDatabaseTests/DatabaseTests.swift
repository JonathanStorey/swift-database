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
        let database = try Database(root: nil)
        try database.execute("CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT)")
        try database.execute("INSERT INTO item (name) VALUES (?)", ["first"])
        #expect(try database.execute("SELECT name FROM item") == [["first"]])
    }

    @Test func reportsSQLErrors() throws {
        let database = try Database(root: nil)
        let error = #expect(throws: Database.Error.self) {
            try database.execute("NOT VALID SQL")
        }
        #expect(error?.code == SQLITE_ERROR)
        #expect(error?.message.isEmpty == false)
    }

    @Test func reportsOpenErrors() {
        let error = #expect(throws: Database.Error.self) {
            try Database(root: URL(filePath: "/dev/null/Database"))
        }
        #expect(error?.code == SQLITE_CANTOPEN)
    }

    @Test func keepsItsServer() throws {
        struct Server: SyncableServer {
            func fetch(since token: Date?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Date) throws -> Void) async throws {}
            func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {}
        }
        #expect(try Database(root: nil).server == nil)
        #expect(try Database(root: nil, server: Server()).server is Server)
    }

    @Test func defaultsToDatabaseFolder() {
        #expect(Database.rootURL.lastPathComponent == "Database")
    }

    @Test func createsMissingFolders() throws {
        _ = try Database(root: url)
        #expect(FileManager.default.fileExists(atPath: url.appending(component: "_default.sqlite").path(percentEncoded: false)))
    }

    @Test func registersTypes() throws {
        let database = try Database(for: [V1.Item.self], root: nil)
        #expect(database.schemas.keys.sorted() == ["Item"])
    }

    @Test func createsValuesTable() throws {
        let database = try Database(root: nil)
        let columns = try database.execute(#"SELECT name FROM pragma_table_info('values') ORDER BY cid"#)
        #expect(columns == [["type"], ["key"], ["tag"], ["value"], ["revert"]])
    }

    @Test func keepsSchemasInMemoryOnly() throws {
        _ = try Database(for: [V1.Item.self], root: url)
        let database = try Database(for: [V2.Item.self], root: url)
        #expect(database.schemas["Item"] == (try JSONSchema(for: V2.Item.self)))
        #expect(try database.execute("SELECT name FROM sqlite_schema WHERE name = '_schemas'").isEmpty)
    }

    @Test func keepsEachStoreInItsOwnFile() throws {
        let database = try Database(root: url)
        try database.save([.insert(Item(id: "1"), store: "work")])
        #expect(FileManager.default.fileExists(atPath: url.appending(component: "776f726b.sqlite").path(percentEncoded: false)))
        #expect(try database.execute(#"SELECT key FROM "values""#, in: "work") == [["1"]])
        #expect(try database.execute(#"SELECT key FROM "values""#).isEmpty)
    }

    @Test func findsStoresOnDiskWhenReopened() throws {
        try Database(root: url).save([.insert(Item(id: "1"), store: "work"), .insert(Item(id: "2"))])
        #expect(try Database(root: url).storages() == [.default, "work"])
    }

    @Test func removalsAloneCreateNoFile() throws {
        let database = try Database(root: url)
        try database.save([.remove(Item(id: "1"), store: "work")])
        try database.save(server: [.remove(type: "Item", key: "1", store: "home")])
        #expect(!FileManager.default.fileExists(atPath: url.appending(component: "776f726b.sqlite").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: url.appending(component: "686f6d65.sqlite").path(percentEncoded: false)))
    }

    @Test func encodesStoreFileNames() throws {
        let database = try Database(root: url)
        #expect(database.url(for: .default)?.lastPathComponent == "_default.sqlite")
        #expect(database.url(for: "Work")?.lastPathComponent == "576f726b.sqlite")
        #expect(database.url(for: .inMemory) == nil)
        #expect(Database.Storage.default != "_default" && Database.Storage.inMemory != "_memory")
        let names = ["work", "Work", "_default", "_memory", "zone a/é", String(repeating: "a", count: 124)]
        let decoded = names.map { name in Database.Storage.named(name).fileName.flatMap { Database.Storage(fileName: $0) } }
        #expect(decoded == names.map { name in Optional(Database.Storage.named(name)) })
        #expect(Database.Storage(fileName: "_default") == .default)
        let invalid = ["", "abc", "XY", "zz", "+a", "776F"].compactMap { Database.Storage(fileName: $0) }
        #expect(invalid.isEmpty)
    }

    @Test func keepsNamesExactlyAcrossReopening() throws {
        try Database(root: url).save([.insert(Item(id: "1"), store: "Zone A")])
        #expect(try Database(root: url).storages() == [.default, "Zone A"])
    }

    @Test func removesAStoreAndItsFiles() throws {
        let database = try Database(root: url)
        try database.save([.insert(Item(id: "1"), store: "work"), .insert(Item(id: "2"))])
        let file = try #require(database.url(for: "work")).path(percentEncoded: false)
        try database.removeAll(keepingValues: false, in: "work")
        #expect(["", "-wal", "-shm"].allSatisfy { !FileManager.default.fileExists(atPath: file + $0) })
        #expect(database.storages() == [.default])
        #expect(try database.execute(#"SELECT key FROM "values""#) == [["2"]])

        try database.save([.insert(Item(id: "3"), store: "work")])
        #expect(try database.execute(#"SELECT key FROM "values""#, in: "work") == [["3"]])
    }

    @Test func removesEveryStore() throws {
        let database = try Database(root: url)
        try database.save([.insert(Item(id: "1"), store: "work"), .insert(Item(id: "2")), .insert(Item(id: "3"), store: .inMemory)])
        try database.removeAll(keepingValues: false)
        #expect(database.storages().isEmpty)
        #expect(try database.execute(#"SELECT key FROM "values""#).isEmpty)
        #expect(try database.execute(#"SELECT key FROM "values""#, in: .inMemory).isEmpty)
    }

    @Test func removesAStoreWithNoFileOrInMemory() throws {
        let database = try Database(root: url)
        try database.removeAll(keepingValues: false, in: "never")
        #expect(database.url(for: "never").map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } == false)
        try database.save([.insert(Item(id: "1"), store: .inMemory)])
        try database.removeAll(keepingValues: false, in: .inMemory)
        #expect(try database.execute(#"SELECT key FROM "values""#, in: .inMemory).isEmpty)
    }

    @Test func keepsInMemoryValuesOutOfFiles() throws {
        let database = try Database(root: url)
        try database.save([.insert(Item(id: "1"), store: .inMemory)])
        #expect(try database.execute(#"SELECT key FROM "values""#, in: .inMemory) == [["1"]])
        #expect(!FileManager.default.fileExists(atPath: url.appending(component: "_memory.sqlite").path(percentEncoded: false)))
    }
}

private struct Item: Codable, Identifiable {
    var id: String
}
