import CSQLite
import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A server that describes each type by its full name, and refuses a type named `Refused`.
private struct NamingServer: SyncableServer {
    typealias Zone = String?
    typealias Token = Int
    struct Refusal: Error {}

    func schema(for type: any Codable.Type) throws -> String {
        guard String(describing: type) != "Refused" else { throw Refusal() }
        return String(reflecting: type)
    }

    func fetchChanges(into session: Database<NamingServer>.Session) async throws {}
    func sendChanges(from session: Database<NamingServer>.Session) async throws {}
}

/// An app type with the name the database's links are registered under.
private enum Spoof {
    struct Reference: Codable {
        var id: String
    }
}

/// A type `NamingServer` cannot sync.
private struct Refused: Codable {
    var id: String
}

struct ServerSchemaTests {
    @Test func aServerWithoutItsOwnSchemaGetsEachTypesJSONSchema() throws {
        let database = try Database(for: [Note.self], server: KeyedServer(), file: nil)
        let session = Database<KeyedServer>.Session(database: database)
        #expect(session.schemas == ["Note": try JSONSchema(for: Note.self), "Reference": try JSONSchema(for: Relationship.Reference.self)])
    }

    @Test func aServerGetsItsOwnSchemaByTypeName() throws {
        let database = try Database(for: [Note.self], server: NamingServer(), file: nil)
        let session = Database<NamingServer>.Session(database: database)
        #expect(session.schemas == ["Note": String(reflecting: Note.self), "Reference": String(reflecting: Relationship.Reference.self)])
        #expect(database.schemas == ["Note": try JSONSchema(for: Note.self), "Reference": try JSONSchema(for: Relationship.Reference.self)])
    }

    @Test func aTypeTheServerRefusesFailsTheOpen() throws {
        let error = #expect(throws: DatabaseError.self) {
            try Database(for: [Note.self, Refused.self], server: NamingServer(), file: nil)
        }
        #expect(error?.message.contains("Refused") == true)
    }

    @Test func aTypeNamedReferenceFailsTheOpen() throws {
        let error = #expect(throws: DatabaseError.self) {
            try Database(for: [Note.self, Spoof.Reference.self], server: KeyedServer(), file: nil)
        }
        #expect(error?.code == SQLITE_MISUSE)
        #expect(error?.message.contains("both named Reference") == true, "\(error?.message ?? "")")
    }

    @Test func aClosedSessionHasNoSchemas() throws {
        var database: Database<NamingServer>? = try Database(for: [Note.self], server: NamingServer(), file: nil)
        let session = Database<NamingServer>.Session(database: database)
        database = nil
        #expect(session.schemas.isEmpty)
    }
}
