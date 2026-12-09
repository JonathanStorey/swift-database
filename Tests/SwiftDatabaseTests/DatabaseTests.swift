import CSQLite
import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// Versions of one type. Each is named `Item`, so they share a schema name.
enum V1 { struct Item: Codable { var name: String } }
enum V2 { struct Item: Codable { var name: Int } }

struct DatabaseTests {
    let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Folder", "Database.sqlite")

    @Test func opensInMemory() throws {
        let database = try LocalDatabase(for: [], file: nil)
        try database.execute("CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT)")
        try database.execute("INSERT INTO item (name) VALUES (?)", ["first"])
        #expect(try database.text("SELECT name FROM item") == [["first"]])
    }

    @Test func reportsSQLErrors() throws {
        let database = try LocalDatabase(for: [], file: nil)
        let error = #expect(throws: DatabaseError.self) {
            try database.execute("NOT VALID SQL")
        }
        guard case .table(SQLITE_ERROR, let message)? = error else {
            Issue.record("Expected a table error, got \(String(describing: error)).")
            return
        }
        #expect(!message.isEmpty)
    }

    @Test func errorsDescribeThemselves() {
        #expect(DatabaseError.schema("Two types named Item.").localizedDescription == "Two types named Item.")
        #expect(DatabaseError.validation(["- $.a", "+ $.b"]).localizedDescription == "- $.a\n+ $.b")
        #expect(DatabaseError.table(code: SQLITE_FULL, message: "database or disk is full").localizedDescription == "SQLite error 13: database or disk is full")
        #expect(DatabaseError.closed.localizedDescription == "The database was released.")
    }

    @Test func reportsOpenErrors() {
        let error = #expect(throws: DatabaseError.self) {
            try LocalDatabase(for: [], file: URL(filePath: "/dev/null/Database.sqlite"))
        }
        #expect(error?.tableCode == SQLITE_CANTOPEN)
    }

    @Test func aTypeNamedReferenceIsRefused() {
        enum Mine { struct Reference: Codable, Identifiable { var id: String } }
        let error = #expect(throws: DatabaseError.self) {
            try LocalDatabase(for: [Mine.Reference.self], file: nil)
        }
        #expect(error?.schemaMessage?.contains("reference rows") == true)
    }

    @Test func theServerDescribesReferencesWheneverATypeHasOne() throws {
        struct Named: SyncableServer {
            typealias Schema = String
            func schema(for type: any Codable.Type) throws -> String { String(reflecting: type) }
        }
        let referencing = try Database(for: [ReferenceTests.Folder.self, ReferenceTests.Note.self, ReferenceTests.Tag.self], server: Named(), file: nil)
        #expect(Database<Named>.Session(database: referencing).schemas["Reference"] == "SwiftDatabase.Relationship.Reference")
        #expect(referencing.schemas["Reference"] == nil)
        let plain = try Database(for: [Note.self], server: Named(), file: nil)
        #expect(Database<Named>.Session(database: plain).schemas.keys.sorted() == ["DataStorage_Note", "Note"])
    }

    @Test func aServerRefusingReferencesFailsTheOpen() {
        struct Unreferenced: SyncableServer {
            struct Refused: Error {}
            func schema(for type: any Codable.Type) throws -> JSONSchema {
                guard String(describing: type) != "Reference" else { throw Refused() }
                return try JSONSchema(for: type)
            }
        }
        let error = #expect(throws: DatabaseError.self) {
            try Database(for: [ReferenceTests.Folder.self, ReferenceTests.Note.self, ReferenceTests.Tag.self], server: Unreferenced(), file: nil)
        }
        #expect(error?.serverError is Unreferenced.Refused)
    }

    @Test func everyServerDefaultsToOneFile() {
        #expect(LocalDatabase.defaultFile.lastPathComponent == "Database.sqlite")
        #expect(Database<KeyedServer>.defaultFile == LocalDatabase.defaultFile)
        #expect(LocalDatabase.defaultFile.deletingLastPathComponent().lastPathComponent == "Database")
    }

    @Test func createsMissingFolders() throws {
        _ = try LocalDatabase(for: [], file: file)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test func registersTypes() throws {
        let database = try LocalDatabase(for: [V1.Item.self], file: nil)
        #expect(database.schemas.keys.sorted() == ["DataStorage_Item", "Item"], "Its values, and those stored under keys.")
    }

    @Test func twoTypesWithOneNameThrow() {
        let error = #expect(throws: DatabaseError.self) {
            try LocalDatabase(for: [V1.Item.self, V2.Item.self], file: nil)
        }
        #expect(error?.schemaMessage?.hasSuffix("V1.Item and SwiftDatabaseTests.V2.Item are both named Item.") == true, "\(String(describing: error))")
    }

    @Test func oneTypeRegisteredTwiceOpens() throws {
        let database = try LocalDatabase(for: [V1.Item.self, V1.Item.self], file: nil)
        #expect(database.schemas.keys.sorted() == ["DataStorage_Item", "Item"])
    }

    @Test func createsTheValuesTableAndItsIndexes() throws {
        let database = try LocalDatabase(for: [], file: nil)
        #expect(try database.text(#"SELECT name FROM pragma_table_info('values') ORDER BY cid"#) == [["id"], ["value"], ["patch"], ["tag"], ["error"], ["modified"]])
        #expect(try database.text(#"SELECT name FROM sqlite_schema WHERE type = 'index' AND tbl_name = 'values' AND sql IS NOT NULL ORDER BY name"#)
            == [["values_pending"], ["values_type"], ["values_zone_type"]])
        #expect(try database.text(#"SELECT name FROM sqlite_schema WHERE type = 'view'"#) == [["references"]])
    }

    @Test func aFileMadeBeforeTheModifiedColumnGainsIt() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: file.path + suffix)) } }
        do {
            let older = try LocalDatabase(for: [], file: file)
            try older.execute(#"ALTER TABLE "values" DROP COLUMN modified"#)
            try older.execute(#"INSERT INTO "values" (id, value) VALUES ('{"id":"1","type":"Note"}', '{"id":"1"}')"#)
        }
        let database = try LocalDatabase(for: [], file: file)
        #expect(try database.text(#"SELECT name FROM pragma_table_info('values') ORDER BY cid"#).last == ["modified"])
        #expect(try database.text(#"SELECT value, modified FROM "values""#) == [[#"{"id":"1"}"#, nil]])
    }

    @Test func queriesByTypeAndZoneUseTheirIndexes() throws {
        let database = try LocalDatabase(for: [], file: nil)
        let byType = try database.text(#"EXPLAIN QUERY PLAN SELECT value FROM "values" WHERE id ->> '$.type' = 'Note'"#)
        let byZone = try database.text(#"EXPLAIN QUERY PLAN DELETE FROM "values" WHERE id -> '$.zone' = json('"work"')"#)
        #expect(byType.contains { $0.last??.contains("values_type") == true })
        let byTypeInZone = try database.text(#"EXPLAIN QUERY PLAN SELECT value FROM "values" WHERE id ->> '$.type' = 'Note' AND id -> '$.zone' = json('"work"')"#)
        #expect(byZone.contains { $0.last??.contains("values_zone_type") == true })
        #expect(byTypeInZone.contains { $0.last??.contains("values_zone_type (<expr>=? AND <expr>=?)") == true }, "\(byTypeInZone)")
    }

    @Test func keepsSchemasInMemoryOnly() throws {
        _ = try LocalDatabase(for: [V1.Item.self], file: file)
        let database = try LocalDatabase(for: [V2.Item.self], file: file)
        #expect(database.schemas["Item"] == (try JSONSchema(for: V2.Item.self)))
    }
}
