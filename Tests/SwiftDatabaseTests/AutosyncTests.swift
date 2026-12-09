import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server that counts its syncs and confirms every pending change, failing the first `failures` fetches.
private final class CountingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Token = Int
    typealias Tag = String
    typealias Snapshot = Database<CountingServer>.Snapshot
    struct Failure: Error, Codable, Hashable {}

    let failures: Int
    let fetches = Mutex(0)

    init(failures: Int = 0) { self.failures = failures }

    func fetchChanges(into session: Database<CountingServer>.Session) async throws {
        let count: Int = fetches.withLock { $0 += 1; return $0 }
        if count <= failures { throw Failure() }
    }

    func sendChanges(from session: Database<CountingServer>.Session) async throws {
        let rows = try session.pending()
        try session.transaction { batch in
            for row in rows { batch.rebase(snapshot: Snapshot(id: row.id, json: row.json, tag: "01")) }
        }
    }

    var syncs: Int { fetches.withLock { $0 } }
}

/// `Database.autosync`: syncs after the app's own changes pause, as the app leaves and as it becomes active.
struct AutosyncTests {
    /// Returns once `condition` holds, or records an issue after two seconds.
    func waitUntil(_ condition: () throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<200 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Never happened.", sourceLocation: sourceLocation)
    }

    @Test func aBurstOfChangesSyncsOnceAfterThePause() async throws {
        let server = CountingServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        #expect(database.autosync == nil, "A database opened in code syncs only when asked.")
        database.autosync = .whenIdle(for: .milliseconds(200))
        for id in ["1", "2", "3"] { try database.transaction { $0.insert(Note(id: id, title: id)) } }
        try await waitUntil { try database.pending().isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.syncs == 1)
    }

    @Test func whatTheServerSavedNeverSyncs() async throws {
        let server = CountingServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        database.autosync = .whenIdle(for: .milliseconds(50))
        try database.save(server: [serverRow("1", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01")])
        database.waitForObservers()
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.syncs == 0)
    }

    @Test func aChangeWaitingAsTheAppLeavesSyncsAtOnce() async throws {
        let server = CountingServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        database.autosync = .whenIdle(for: .seconds(60))
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        database.waitForObservers()
        database.appBecame(active: false)
        try await waitUntil { try database.pending().isEmpty }
        #expect(server.syncs == 1)

        // Leaving again with nothing waiting syncs nothing, and a change saved while away, such as by an autosave on
        // the way out, syncs at once.
        database.appBecame(active: false)
        try database.transaction { $0.insert(Note(id: "2", title: "B")) }
        try await waitUntil { try database.pending().isEmpty }
        #expect(server.syncs == 2)
    }

    @Test func becomingActiveSyncs() async throws {
        let server = CountingServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        database.autosync = .whenActive
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        database.waitForObservers()
        database.appBecame(active: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.syncs == 0, "A change waits for the app to come back.")
        database.appBecame(active: true)
        try await waitUntil { try database.pending().isEmpty }
        #expect(server.syncs == 1)
    }

    @Test func aFailedSyncIsTriedAgainByTheNextTrigger() async throws {
        let server = CountingServer(failures: 1)
        let database = try Database(for: [Note.self], server: server, file: nil)
        database.autosync = .whenIdle(for: .milliseconds(50))
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await waitUntil { server.syncs == 1 }
        #expect(try database.pending().count == 1)
        database.appBecame(active: true)
        try await waitUntil { try database.pending().isEmpty }
    }

    @Test func nilStopsSyncingOnItsOwn() async throws {
        let server = CountingServer()
        let database = try Database(for: [Note.self], server: server, file: nil)
        database.autosync = .whenIdle(for: .milliseconds(50))
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        database.autosync = nil
        try database.transaction { $0.insert(Note(id: "2", title: "B")) }
        database.appBecame(active: true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.syncs == 0)
    }

    @Test func aServerWithNothingToSyncNeverSyncsOnItsOwn() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        database.autosync = .whenActive
        #expect(database.autosync == nil)
    }
}
