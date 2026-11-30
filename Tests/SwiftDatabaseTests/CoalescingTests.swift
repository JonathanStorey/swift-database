import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server whose first fetch of `"zone"` waits until the test opens it, so other syncs arrive while it runs.
private final class SlowServer: SyncableServer {
    struct Failure: Error {}

    let fails: Bool
    /// Whether the first fetch of `"zone"` has started and is waiting.
    let entered = Mutex(false)
    /// Whether the waiting fetch may continue.
    let opened = Mutex(false)
    /// How many times each call ran: `"all"`, a store's name, or `"send"`.
    let counts = Mutex<[String: Int]>([:])

    init(fails: Bool = false) { self.fails = fails }

    func fetch(since token: Int?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Int) throws -> Void) async throws {
        var name = "all"
        switch storage {
        case .named(let store): name = store
        case .some: name = "default"
        case nil: break
        }
        let count = counts.withLock { $0[name, default: 0] += 1; return $0[name]! }
        if name == "zone", count == 1 {
            entered.withLock { $0 = true }
            while !opened.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        if fails, name == "zone" { throw Failure() }
    }

    func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        counts.withLock { $0["send", default: 0] += 1 }
        try batch(Dictionary(changes.map { ($0.row.id, Data([9])) }, uniquingKeysWith: { $1 }))
    }

    func count(_ name: String) -> Int { counts.withLock { $0[name] ?? 0 } }

    /// Waits until the first fetch of `"zone"` is in progress.
    func waitUntilEntered() async throws {
        while !entered.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
    }

    func open() { opened.withLock { $0 = true } }
}

private struct Note: Codable, Identifiable {
    var id: String
}

struct CoalescingTests {
    @Test func overlappingSyncsOfAStoreShareOneMoreRun() async throws {
        let server = SlowServer()
        let database = try Database(root: nil, server: server)
        let first = Task { try await database.sync(in: "zone") }
        try await server.waitUntilEntered()
        let others = (1...5).map { _ in Task { try await database.sync(in: "zone") } }
        // Let every other call reach the store's queue before the first run ends.
        try await Task.sleep(for: .milliseconds(200))
        server.open()
        try await first.value
        for other in others { try await other.value }
        #expect(server.count("zone") == 2)
    }

    @Test func aChangeSavedDuringARunIsSentByTheRunQueuedAfterIt() async throws {
        let server = SlowServer()
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1"), store: "zone")])
        let first = Task { try await database.sync(in: "zone") }
        try await server.waitUntilEntered()
        try database.save([.insert(Note(id: "2"), store: "zone")])
        let second = Task { try await database.sync(in: "zone") }
        try await Task.sleep(for: .milliseconds(200))
        server.open()
        try await first.value
        try await second.value
        #expect(try database.pending(in: "zone").isEmpty)
        #expect(server.count("zone") == 2)
    }

    @Test func aSyncAfterTheLastOneEndedRunsAgain() async throws {
        let server = SlowServer()
        server.open()
        let database = try Database(root: nil, server: server)
        try await database.sync(in: "zone")
        try await database.sync(in: "zone")
        try await database.sync(in: "zone")
        #expect(server.count("zone") == 3)
        #expect(server.count("all") == 3)
    }

    @Test func otherStoresNeverWaitForABusyOne() async throws {
        let server = SlowServer()
        let database = try Database(root: nil, server: server)
        let busy = Task { try await database.sync(in: "zone") }
        try await server.waitUntilEntered()
        try await database.sync(in: "other")
        #expect(server.count("other") == 1)
        #expect(server.count("zone") == 1)
        server.open()
        try await busy.value
    }

    @Test func everyCallSharingAFailedRunGetsItsError() async throws {
        let server = SlowServer(fails: true)
        let database = try Database(root: nil, server: server)
        let first = Task { try await database.sync(in: "zone") }
        try await server.waitUntilEntered()
        let others = (1...3).map { _ in Task { try await database.sync(in: "zone") } }
        try await Task.sleep(for: .milliseconds(200))
        server.open()
        await #expect(throws: SlowServer.Failure.self) { try await first.value }
        for other in others {
            await #expect(throws: SlowServer.Failure.self) { try await other.value }
        }
        #expect(server.count("zone") == 2)
    }

    @Test func theNextSyncAfterAFailureStartsFresh() async throws {
        let server = SlowServer(fails: true)
        server.open()
        let database = try Database(root: nil, server: server)
        await #expect(throws: SlowServer.Failure.self) { try await database.sync(in: "zone") }
        await #expect(throws: SlowServer.Failure.self) { try await database.sync(in: "zone") }
        #expect(server.count("zone") == 2)
        #expect(database.runs.withLock { $0.running.isEmpty && $0.queued.isEmpty })
    }
}
