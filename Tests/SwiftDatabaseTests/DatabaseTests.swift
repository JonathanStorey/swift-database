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

    @Test func createsTheTablesAndTheirIndexes() throws {
        let database = try LocalDatabase(for: [], file: nil)
        #expect(try database.text(#"SELECT name FROM pragma_table_info('values') ORDER BY cid"#).map { $0[0] }
            == ["zone", "owner", "type", "id", "value", "base", "tag", "error", "modified"])
        #expect(try database.text(#"SELECT name FROM pragma_table_info('references') ORDER BY cid"#).map { $0[0] }
            == ["zone", "owner", "id", "source_type", "source_path", "source_id", "target_type", "target_path", "target_id", "timestamp", "base", "tag", "error", "modified"])
        #expect(try database.text(#"SELECT name FROM sqlite_schema WHERE type = 'index' AND sql IS NOT NULL ORDER BY name"#)
            == [["references_pending"], ["references_source"], ["references_target"], ["values_pending"]])
        #expect(try database.text(#"SELECT name FROM sqlite_schema WHERE type = 'view'"#) == [["snapshots"]])
    }

    @Test func anOlderFileMovesOverOnce() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: file.path + suffix)) } }
        let note = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("1"))
        let tag = Relationship.Reference.Path(type: "Tag", path: nil, id: .number("7"))
        let reference = Relationship.Reference(source: note, target: tag)
        let referenceJSON: String = try #require(JSONRepresentation(reference).storedText)
        do {
            // The table as versions before this one made it, before `modified` was added.
            let older = try Connection(path: file.path)
            try older.execute(#"CREATE TABLE "values" (id TEXT PRIMARY KEY, value TEXT, patch TEXT, tag BLOB, error BLOB) STRICT, WITHOUT ROWID"#)
            try older.execute(#"CREATE VIEW "references" AS SELECT id FROM "values""#)
            // Each patch as older versions wrote it: the difference that takes the value back to the synced one.
            func patch(_ synced: String?, from value: String) -> String? {
                let synced: JSONRepresentation = synced.flatMap(JSONRepresentation.init(text:)) ?? .null
                return synced.difference(from: JSONRepresentation(text: value)!).text
            }
            let rows: [[(any Sendable)?]] = [
                // Synced, edited since: the patch leads back to the base.
                [#"{"id":"1","type":"Note","zone":"Default"}"#, #"{"id":"1","title":"B"}"#, patch(#"{"id":"1","title":"A"}"#, from: #"{"id":"1","title":"B"}"#), Data(#""01""#.utf8)],
                // Never synced, written before zones.
                [#"{"id":"2","type":"Note"}"#, #"{"id":"2","title":"C"}"#, patch(nil, from: #"{"id":"2","title":"C"}"#), nil],
                // In a zone another account shared.
                [#"{"id":"3","type":"Note","zone":{"name":"Trip","owner":"_abc"}}"#, #"{"id":"3","title":"D"}"#, nil, nil],
                // A reference, never synced.
                [JSONRepresentation(identifier: ["id": reference.id.uuidString, "type": "Reference", "zone": "Default"]).text, referenceJSON,
                 patch(nil, from: referenceJSON), nil],
            ]
            for row in rows { try older.execute(#"INSERT INTO "values" (id, value, patch, tag) VALUES (?, ?, ?, ?)"#, row) }
        }
        let database = try LocalDatabase(for: [], file: file)
        #expect(try database.text(#"SELECT zone, owner, type, id, value, base, CAST(tag AS TEXT), modified FROM "values" ORDER BY id"#) == [
            ["Default", "", "Note", #""1""#, #"{"id":"1","title":"B"}"#, #"{"id":"1","title":"A"}"#, #""01""#, nil],
            ["Default", "", "Note", #""2""#, #"{"id":"2","title":"C"}"#, "null", nil, nil],
            ["Trip", "_abc", "Note", #""3""#, #"{"id":"3","title":"D"}"#, nil, nil, nil],
        ])
        #expect(try database.text(#"SELECT id ->> '$', source_type, source_path, source_id, target_type, target_path, target_id, timestamp, base FROM "references""#) == [
            [reference.id.uuidString, "Note", "tags", #""1""#, "Tag", "", "7", reference.timestamp.rawValue.uuidString, "null"],
        ])
        #expect(try database.text(#"SELECT value FROM snapshots WHERE type = 'Reference'"#).first?.first.flatMap { $0.flatMap(JSONRepresentation.init(text:)) }
            == JSONRepresentation(text: referenceJSON))
        #expect(try database.text("SELECT name FROM sqlite_schema WHERE name IN ('values_old', 'references')").map { $0[0] } == ["references"])
        // Opened again, nothing moves.
        _ = try LocalDatabase(for: [], file: file)
    }

    @Test func queriesByTypeAndZoneUseThePrimaryKey() throws {
        let database = try LocalDatabase(for: [], file: nil)
        let byTypeInZone = try database.text(#"EXPLAIN QUERY PLAN SELECT value FROM "values" WHERE zone = 'work' AND owner = '' AND type = 'Note'"#)
        let byZone = try database.text(#"EXPLAIN QUERY PLAN DELETE FROM "values" WHERE zone = 'work' AND owner = ''"#)
        #expect(byTypeInZone.contains { $0.last??.contains("PRIMARY KEY (zone=? AND owner=? AND type=?)") == true }, "\(byTypeInZone)")
        #expect(byZone.contains { $0.last??.contains("PRIMARY KEY (zone=? AND owner=?)") == true }, "\(byZone)")
    }

    @Test func keepsSchemasInMemoryOnly() throws {
        _ = try LocalDatabase(for: [V1.Item.self], file: file)
        let database = try LocalDatabase(for: [V2.Item.self], file: file)
        #expect(database.schemas["Item"] == (try JSONSchema(for: V2.Item.self)))
    }

    @Test func anIDIsItsStoredTextAndEncodesItsValue() throws {
        typealias ID = LocalDatabase.Snapshot.ID
        let number = ID(type: "Note", id: 42, zone: .default), text = ID(type: "Note", id: "a/b", zone: "Work")
        #expect(number.id == "42" && text.id == #""a/b""#, "Canonical JSON text, as the id column holds it.")
        #expect(number == ID(type: "Note", stored: "42", zone: .default))
        #expect(number.value == 42 && text.value == "a/b")
        #expect(number.text == #"{"id":42,"type":"Note","zone":"Default"}"#, "Encoded with the id as its JSON value, as before.")
        #expect(ID(text: text.text) == text)
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "a/b", title: "A")) }
        #expect(try database.rows(where: "type = 'Note'", from: #""values""#).map(\.id) == [ID(Note.self, id: "a/b")], "A row read back is the id made in code.")
    }
}
