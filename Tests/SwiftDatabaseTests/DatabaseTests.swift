import CSQLite
@testable import SwiftDatabase
import Testing

struct DatabaseTests {
    @Test func opensInMemory() async throws {
        let database = try Database()
        try await database.execute("CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT)")
        try await database.execute("INSERT INTO item (name) VALUES ('first')")
    }

    @Test func reportsSQLErrors() async throws {
        let database = try Database()
        let error = await #expect(throws: Database.Error.self) {
            try await database.execute("NOT VALID SQL")
        }
        #expect(error?.code == SQLITE_ERROR)
        #expect(error?.message.isEmpty == false)
    }

    @Test func reportsOpenErrors() {
        let error = #expect(throws: Database.Error.self) {
            try Database(path: "/no-such-directory/database.sqlite")
        }
        #expect(error?.code == SQLITE_CANTOPEN)
    }
}
