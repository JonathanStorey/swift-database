import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose first fetch waits until the test opens it, so other syncs arrive while it runs.
private final class SlowServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Token = Int
    typealias Tag = String
    typealias Snapshot = Database<SlowServer>.Snapshot
    struct Failure: Error, Codable, Hashable {}

    let fails: Bool
    /// Whether the first fetch has started and is waiting.
    let entered = Mutex(false)
    /// Whether the waiting fetch may continue.
    let opened = Mutex(false)
    /// How many times each call ran: `"fetch"` or `"send"`.
    let counts = Mutex<[String: Int]>([:])

    init(fails: Bool = false) { self.fails = fails }

    func fetchChanges(into session: Database<SlowServer>.Session) async throws {
        let count = counts.withLock { $0["fetch", default: 0] += 1; return $0["fetch"]! }
        if count == 1 {
            entered.withLock { $0 = true }
            while !opened.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        if fails { throw Failure() }
    }

    func sendChanges(from session: Database<SlowServer>.Session) async throws {
        counts.withLock { $0["send", default: 0] += 1 }
        let rows = try session.pending()
        try session.transaction { batch in
            for row in rows { batch.rebase(snapshot: Snapshot(id: row.id, json: row.json, tag: "09")) }
        }
    }

    func count(_ name: String) -> Int { counts.withLock { $0[name] ?? 0 } }

    /// Waits until the first fetch is in progress.
    func waitUntilEntered() async throws {
        while !entered.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
    }

    func open() { opened.withLock { $0 = true } }
}

struct CoalescingTests {
    @Test func overlappingSyncsShareOneMoreRun() async throws {
        let server = SlowServer()
        let database = try Database(for: [], server: server, file: nil)
        let first = Task { try await database.sync() }
        try await server.waitUntilEntered()
        let others = (1...5).map { _ in Task { try await database.sync() } }
        // Let every other call reach the queue before the first run ends.
        try await Task.sleep(for: .milliseconds(200))
        server.open()
        try await first.value
        for other in others { try await other.value }
        #expect(server.count("fetch") == 2)
    }

    @Test func aChangeSavedDuringARunIsSentByTheRunQueuedAfterIt() async throws {
        let server = SlowServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let first = Task { try await database.sync() }
        try await server.waitUntilEntered()
        try database.transaction { $0.insert(Note(id: "2", title: "B")) }
        let second = Task { try await database.sync() }
        try await Task.sleep(for: .milliseconds(200))
        server.open()
        try await first.value
        try await second.value
        #expect(try database.pending().isEmpty)
        #expect(server.count("fetch") == 2)
    }

    @Test func aSyncAfterTheLastOneEndedRunsAgain() async throws {
        let server = SlowServer()
        server.open()
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        try await database.sync()
        try await database.sync()
        #expect(server.count("fetch") == 3)
    }

    @Test func everyCallSharingAFailedRunGetsItsError() async throws {
        let server = SlowServer(fails: true)
        let database = try Database(for: [], server: server, file: nil)
        let first = Task { try await database.sync() }
        try await server.waitUntilEntered()
        let others = (1...3).map { _ in Task { try await database.sync() } }
        try await Task.sleep(for: .milliseconds(200))
        server.open()
        let error = await #expect(throws: DatabaseError.self) { try await first.value }
        #expect(error?.serverError is SlowServer.Failure, "The server's own error, kept as it threw it.")
        for other in others {
            let error = await #expect(throws: DatabaseError.self) { try await other.value }
            #expect(error?.serverError is SlowServer.Failure, "The server's own error, kept as it threw it.")
        }
        #expect(server.count("fetch") == 2)
    }

    @Test func theNextSyncAfterAFailureStartsFresh() async throws {
        let server = SlowServer(fails: true)
        server.open()
        let database = try Database(for: [], server: server, file: nil)
        let error = await #expect(throws: DatabaseError.self) { try await database.sync() }
        #expect(error?.serverError is SlowServer.Failure, "The server's own error, kept as it threw it.")
        let again = await #expect(throws: DatabaseError.self) { try await database.sync() }
        #expect(again?.serverError is SlowServer.Failure, "The server's own error, kept as it threw it.")
        #expect(server.count("fetch") == 2)
        #expect(database.runs.withLock { $0.running == nil && $0.queued == nil })
    }
}
