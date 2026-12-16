import Foundation
import Observation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server that tags each value with its record's version and when it last synced, as a type of its own.
private struct VersionedServer: SyncableServer {
    typealias Token = Int

    struct Tag: Codable, Hashable, Sendable {
        var version: Int
        var synced: Date
    }

    func fetchChanges(into session: Database<VersionedServer>.Session) async throws {}
    func sendChanges(from session: Database<VersionedServer>.Session) async throws {}
}

/// A server's `Tag`: stored as JSON in each value's row, handed back typed, and read by a context.
@MainActor
struct TagTests {
    private typealias Snapshot = Database<VersionedServer>.Snapshot
    private let database: Database<VersionedServer>
    private let session: Database<VersionedServer>.Session
    private let note = Note(id: "1", title: "A")
    private let first = VersionedServer.Tag(version: 1, synced: Date(timeIntervalSince1970: 1_000))

    init() throws {
        database = try Database(for: [Note.self], server: VersionedServer(), file: nil)
        session = Database<VersionedServer>.Session(database: database)
    }

    /// The server's snapshot of `note`, titled `title`, as it fetched or accepted it with `tag`.
    private func fetched(_ title: String, tag: VersionedServer.Tag?) -> Snapshot {
        Snapshot(id: Snapshot.ID(Note.self, id: note.id, zone: Zone.default), json: Data(#"{"id":"1","title":"\#(title)"}"#.utf8), tag: tag)
    }

    @Test func aTagIsStoredAsJSONAndHandedBackAsTheServersType() throws {
        try session.transaction { $0.merge(snapshot: fetched("A", tag: first)) }
        let id = Snapshot.ID(Note.self, id: note.id, zone: Zone.default)
        #expect(try session.fetch(id: id)?.tag == first)
        #expect(try database.text(#"SELECT json_extract(CAST(tag AS TEXT), '$.version', '$.synced') FROM "values""#) == [["[1,-978306200]"]], "JSON, in whatever key order the encoder chose.")
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        #expect(try session.pending().map(\.tag) == [first], "Each pending snapshot carries the tag of the version it changes.")
    }

    @Test func aTagThatNoLongerDecodesReadsAsNone() throws {
        try session.transaction { $0.merge(snapshot: fetched("A", tag: first)) }
        try database.execute(#"UPDATE "values" SET tag = X'01'"#)
        let id = Snapshot.ID(Note.self, id: note.id, zone: Zone.default)
        let stored = try #require(try session.fetch(id: id))
        #expect(stored.tag == nil)
        #expect(stored.json != nil, "The value itself still reads.")
    }

    @Test func aContextReadsATagAndHearsANewOne() async throws {
        let context = Database<VersionedServer>.Context(database)
        #expect(try context.tag(of: note) == nil, "Never synced.")
        try session.transaction { $0.merge(snapshot: fetched("A", tag: first)) }
        #expect(try context.tag(of: note) == first)
        #expect(try context.tag(of: note, in: "Work") == nil, "Another zone's value.")
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.tag(of: note)
        } onChange: {
            changed.withLock { $0 = true }
        }
        let second = VersionedServer.Tag(version: 2, synced: Date(timeIntervalSince1970: 2_000))
        try session.transaction { $0.merge(snapshot: fetched("A", tag: second)) }
        database.waitForObservers()
        for _ in 0..<10_000 where !changed.withLock({ $0 }) { await Task.yield() }
        let didChange: Bool = changed.withLock { $0 }
        #expect(didChange)
        #expect(try context.tag(of: note) == second)
    }

    @Test func aValueIsPendingFromItsFirstChangeUntilTheServerAcceptsIt() throws {
        let context = Database<VersionedServer>.Context(database)
        try session.transaction { $0.merge(snapshot: fetched("A", tag: first)) }
        #expect(try !context.isPending(note), "As the server sent it.")
        context.insert(Note(id: "1", title: "B"))
        #expect(try context.isPending(note), "A draft.")
        context.rollback()
        #expect(try !context.isPending(note), "Rolled back.")
        context.insert(Note(id: "1", title: "A"))
        #expect(try !context.isPending(note), "A draft that changes nothing.")
        context.insert(Note(id: "1", title: "B"))
        try context.save()
        #expect(try context.isPending(note), "Saved, not yet sent.")
        let sent: Snapshot = try #require(try session.pending().first)
        let second = VersionedServer.Tag(version: 2, synced: Date(timeIntervalSince1970: 2_000))
        try session.transaction { $0.rebase(snapshot: Snapshot(id: sent.id, json: sent.json, tag: second)) }
        #expect(try !context.isPending(note), "Accepted.")
        #expect(try context.tag(of: note) == second)
        try context.delete(note)
        #expect(try context.isPending(note), "A deletion.")
    }

    @Test func aContextHearsAValueBecomePending() async throws {
        let context = Database<VersionedServer>.Context(database)
        try session.transaction { $0.merge(snapshot: fetched("A", tag: first)) }
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.isPending(note)
        } onChange: {
            changed.withLock { $0 = true }
        }
        context.insert(Note(id: "1", title: "B"))
        #expect(changed.withLock { $0 }, "An edit.")
    }

    @Test func aContextHearsTheServerAcceptAValue() async throws {
        let context = Database<VersionedServer>.Context(database)
        context.insert(Note(id: "1", title: "B"))
        try context.save()
        let sent: Snapshot = try #require(try session.pending().first)
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.isPending(note)
        } onChange: {
            changed.withLock { $0 = true }
        }
        let confirmed = Mutex<Set<Snapshot.ID>>([])
        let observer = database.observe { transaction in
            if transaction.ids.isEmpty { confirmed.withLock { $0.formUnion(transaction.confirmed) } }
        }
        try session.transaction { $0.rebase(snapshot: Snapshot(id: sent.id, json: sent.json, tag: first)) }
        database.waitForObservers()
        for _ in 0..<10_000 where !changed.withLock({ $0 }) { await Task.yield() }
        let didChange: Bool = changed.withLock { $0 }
        #expect(didChange, "A sync badge clears.")
        #expect(confirmed.withLock { $0 } == [sent.id], "Heard as confirmed, the value unchanged.")
        #expect(try !context.isPending(note))
        _ = observer
    }

    @Test func aValueOfAServerThatNeverSyncsIsAlwaysPending() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        context.insert(note)
        try context.save()
        #expect(try context.isPending(note))
        #expect(try context.tag(of: note) == nil)
    }
}
