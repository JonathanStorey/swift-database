import CSQLite
import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing

/// A server that starts like a sync engine: it keeps its session, observes it, and fails to start while `failing`.
private final class StartingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Token = Int
    typealias Tag = String
    struct Failure: Error, Codable, Hashable {}

    let starts = Mutex(0)
    let fetches = Mutex(0)
    let failing = Mutex(false)
    let kept = Mutex<Database<StartingServer>.Session?>(nil)
    let observer = Mutex<Database<StartingServer>.Observer?>(nil)
    let seen = Mutex<[Database<StartingServer>.Transaction]>([])

    func start(session: Database<StartingServer>.Session) async throws {
        starts.withLock { $0 += 1 }
        if failing.withLock({ $0 }) { throw Failure() }
        kept.withLock { $0 = session }
        let observer = try session.observe { transaction in self.seen.withLock { $0.append(transaction) } }
        self.observer.withLock { $0 = observer }
    }

    func fetchChanges(into session: Database<StartingServer>.Session) async throws {
        fetches.withLock { $0 += 1 }
    }

    func sendChanges(from session: Database<StartingServer>.Session) async throws {}
}

struct StartTests {
    @Test func startsOnceAndBeforeTheFirstSync() async throws {
        let server = StartingServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.sync()
        try await database.start()
        try await database.sync()
        #expect(server.starts.withLock { $0 } == 1)
        #expect(server.fetches.withLock { $0 } == 2)
    }

    @Test func aDatabaseErrorFromTheServerIsKeptAsItIs() async throws {
        struct Closed: SyncableServer {
            typealias Zone = String?
            static let defaultZone: String? = nil
            func start(session: Database<Closed>.Session) async throws { throw DatabaseError.closed }
        }
        let database = try Database(for: [Note.self], server: Closed(), file: nil)
        do {
            try await database.sync()
            Issue.record("The sync did not throw.")
        } catch .closed {
            // Kept as the server threw it, and matched as a case.
        } catch {
            Issue.record("Not kept as the server threw it: \(error)")
        }
    }

    @Test func aFailedStartIsTriedAgainAndStopsTheSync() async throws {
        let server = StartingServer()
        server.failing.withLock { $0 = true }
        let database = try Database(for: [Note.self], server: server, file: nil)
        let error = await #expect(throws: DatabaseError.self) { try await database.start() }
        #expect(error?.serverError is StartingServer.Failure, "The server's own error, kept as it threw it.")
        let again = await #expect(throws: DatabaseError.self) { try await database.sync() }
        #expect(again?.serverError is StartingServer.Failure, "The server's own error, kept as it threw it.")
        #expect(server.fetches.withLock { $0 } == 0)
        server.failing.withLock { $0 = false }
        try await database.sync()
        #expect(server.starts.withLock { $0 } == 3)
        #expect(server.fetches.withLock { $0 } == 1)
    }

    @Test func aKeptSessionHearsTheAppAndSavesBetweenSyncs() async throws {
        let server = StartingServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try await database.start()
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let session = try #require(server.kept.withLock { $0 })
        try session.transaction { batch in
            batch.merge(snapshot: serverRow("2", json: Data(#"{"id":"2","title":"B"}"#.utf8), tag: "01"))
            batch.save(token: 5)
        }
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        #expect(try database.token() == 5)
        database.waitForObservers()
        #expect(server.seen.withLock { $0 }.map(\.author) == [nil, "StartingServer"])
    }

    @Test func aKeptSessionDoesNotKeepTheDatabaseAlive() async throws {
        let server = StartingServer()
        weak var released: Database<StartingServer>?
        do {
            let database = try Database(for: [Note.self], server: server, file: nil)
            try await database.start()
            released = database
        }
        #expect(released == nil)
        let session = try #require(server.kept.withLock { $0 })
        #expect(throws: DatabaseError.self) { try session.token() }
    }
}
