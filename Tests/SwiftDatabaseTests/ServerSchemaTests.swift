import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A server that describes each type by its full name, and refuses a type named `Refused`.
private struct NamingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Token = Int
    struct Refusal: Error {}

    func schema(for type: any Codable.Type) throws -> String {
        guard String(describing: type) != "Refused" else { throw Refusal() }
        return String(reflecting: type)
    }

    func fetchChanges(into session: Database<NamingServer>.Session) async throws {}
    func sendChanges(from session: Database<NamingServer>.Session) async throws {}
}

/// A type `NamingServer` cannot sync.
private struct Refused: Codable {
    var id: String
}

struct ServerSchemaTests {
    @Test func aServerWithoutItsOwnSchemaGetsEachTypesJSONSchema() throws {
        let database = try Database(for: [Note.self], server: KeyedServer(), file: nil)
        let session = Database<KeyedServer>.Session(database: database)
        #expect(session.schemas == ["Note": try JSONSchema(for: Note.self), "DataStorage_Note": try JSONSchema(for: Note.self)])
    }

    @Test func aServerGetsItsOwnSchemaByTypeName() throws {
        let database = try Database(for: [Note.self], server: NamingServer(), file: nil)
        let session = Database<NamingServer>.Session(database: database)
        #expect(session.schemas == ["Note": String(reflecting: Note.self), "DataStorage_Note": String(reflecting: Note.self)], "Asked once.")
        #expect(database.schemas == ["Note": try JSONSchema(for: Note.self), "DataStorage_Note": try JSONSchema(for: Note.self)])
    }

    @Test func aTypeTheServerRefusesFailsTheOpen() throws {
        let error = #expect(throws: DatabaseError.self) {
            try Database(for: [Note.self, Refused.self], server: NamingServer(), file: nil)
        }
        #expect(error?.serverError is NamingServer.Refusal, "The server's own error, as it threw it.")
    }

    @Test func aClosedSessionHasNoSchemas() throws {
        var database: Database<NamingServer>? = try Database(for: [Note.self], server: NamingServer(), file: nil)
        let session = Database<NamingServer>.Session(database: database)
        database = nil
        #expect(session.schemas.isEmpty)
    }
}
