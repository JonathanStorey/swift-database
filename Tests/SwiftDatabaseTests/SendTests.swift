import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A counter that merges by adding both sides' changes.
private struct Count: RawRepresentable, Codable, Equatable, Sendable, Mergeable {
    var rawValue: Int

    func merging(with theirs: Count, from base: Count) throws(MergeConflict) -> Count {
        try merging(with: theirs, from: base, using: .rawValue(.sum()))
    }
}

private struct Post: Codable, Identifiable {
    var id: String
    var views: Count
}

/// A server that records what it is sent and accepts all of it with `tag`, or none of it.
private final class Uploader: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Token = Int
    typealias Tag = String
    typealias Snapshot = Database<Uploader>.Snapshot

    let tag: String?
    let accepts: Bool
    /// Runs while the upload is in flight, before the server answers.
    let inFlight = Mutex<(@Sendable () throws -> Void)?>(nil)
    /// Each call, `"fetch"` or `"send"`, in order.
    let calls = Mutex<[String]>([])
    /// Everything handed to `send`, in order.
    let sent = Mutex<[Snapshot]>([])

    init(tag: String? = "07", accepts: Bool = true) {
        self.tag = tag
        self.accepts = accepts
    }

    func fetchChanges(into session: Database<Uploader>.Session) async throws {
        calls.withLock { $0.append("fetch") }
    }

    func sendChanges(from session: Database<Uploader>.Session) async throws {
        let rows = try session.pending()
        guard !rows.isEmpty else { return }
        calls.withLock { $0.append("send") }
        sent.withLock { $0 += rows }
        try inFlight.withLock { $0 }?()
        guard accepts else { return }
        try session.transaction { batch in
            for row in rows { batch.rebase(snapshot: Snapshot(id: row.id, json: row.json, tag: tag)) }
        }
    }
}
private extension Database {
    /// The stored value, patch and text tag for `key`, or `nil` when there is no row.
    func stored(_ key: String) throws -> (value: JSONRepresentation?, patch: String?, tag: String?)? {
        try text(
            #"SELECT value, patch, CAST(tag AS TEXT) ->> '$' FROM "values" WHERE id ->> '$.id' = ?"#, [key]
        ).first.map { ($0[0].flatMap(JSONRepresentation.init(text:)), $0[1], $0[2]) }
    }

    /// The value at the last sync for `key`: its value with its patch applied.
    func synced(_ key: String) throws -> JSONRepresentation? {
        guard let row = try stored(key) else { return nil }
        let value = row.value ?? .null
        guard let patch = row.patch else { return value }
        return value.applying(try JSONDecoder().decode(JSONDifference.self, from: Data(patch.utf8)))
    }
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}

struct SendTests {
    @Test func fetchesBeforeSending() async throws {
        let server = Uploader()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await database.sync()
        #expect(server.calls.withLock { $0 } == ["fetch", "send"])
    }

    @Test func sendsNothingWhenNothingIsPending() async throws {
        let server = Uploader()
        let database = try Database(for: [], server: server, file: nil)
        try await database.sync()
        #expect(server.calls.withLock { $0 } == ["fetch"])
    }

    @Test func sendsPendingValuesWithTheirTags() async throws {
        let server = Uploader()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.save(server: [serverRow("1", type: "Note", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01")])
        try database.transaction { $0.insert([Note(id: "1", title: "B"), Note(id: "2", title: "C")]) }
        try await database.sync()
        let sent = server.sent.withLock { $0 }
        #expect(sent.map(\.id.id) == ["1", "2"])
        #expect(sent.map(\.tag) == ["01", nil])
        #expect(sent.map { $0.json.flatMap(JSONRepresentation.init(data:)) } == [json(#"{"id":"1","title":"B"}"#), json(#"{"id":"2","title":"C"}"#)])
    }

    @Test func aConfirmedValueIsInSyncWithItsNewTag() async throws {
        let database = try Database(for: [Note.self], server: Uploader(), file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await database.sync()
        let row = try #require(try database.stored("1"))
        #expect(row.patch == nil)
        #expect(row.tag == "07")
        #expect(try database.pending().isEmpty)
    }

    @Test func aServerWithoutTagsStillConfirms() async throws {
        let database = try Database(for: [Note.self], server: Uploader(tag: nil), file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await database.sync()
        let row = try #require(try database.stored("1"))
        #expect(row.patch == nil)
        #expect(row.tag == nil)
    }

    @Test func aConfirmedRemovalLeavesNothing() async throws {
        let server = Uploader()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.save(server: [serverRow("1", type: "Note", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01")])
        try database.transaction { $0.delete(Note(id: "1", title: "A")) }
        try await database.sync()
        let sent = try #require(server.sent.withLock { $0 }.first)
        #expect(sent.id == Uploader.Snapshot.ID(type: "Note", id: "1", zone: nil) && sent.json == nil && sent.tag == "01")
        #expect(sent.patch != nil, "A removal reverts to the synced value.")
        #expect(try database.stored("1") == nil)
    }

    @Test func rejectedChangesStayPending() async throws {
        let database = try Database(for: [Note.self], server: Uploader(accepts: false), file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await database.sync()
        #expect(try database.pending().count == 1)
        #expect(try database.stored("1")?.tag == nil)
    }

    @Test func anEditDuringTheUploadStaysPendingAgainstWhatWasSent() async throws {
        let server = Uploader()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        server.inFlight.withLock { $0 = { try database.transaction { $0.insert(Note(id: "1", title: "B")) } } }
        try await database.sync()
        let row = try #require(try database.stored("1"))
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == "07")
        #expect(try database.synced("1") == json(#"{"id":"1","title":"A"}"#))
        #expect(try database.pending().count == 1)
    }

    @Test func aRemovalDuringTheUploadIsSentNext() async throws {
        let server = Uploader()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        // Never synced, so the app's removal deletes the row outright, but the server is about to have it.
        server.inFlight.withLock { $0 = { try database.transaction { $0.delete(Note(id: "1", title: "A")) } } }
        try await database.sync()
        let row = try #require(try database.stored("1"))
        #expect(row.value == nil)
        #expect(row.tag == "07")
        let pending = try database.pending()
        #expect(pending.map(\.id) == [Uploader.Snapshot.ID(type: "Note", id: "1", zone: nil)])
        #expect(pending.first?.json == nil && pending.first?.tag == "07" && pending.first?.patch != nil)
    }

    @Test func aRecreationDuringARemovalsUploadIsSentAsNew() async throws {
        let server = Uploader()
        let database = try Database(for: [Note.self], server: server, file: nil)
        try database.save(server: [serverRow("1", type: "Note", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01")])
        try database.transaction { $0.delete(Note(id: "1", title: "A")) }
        server.inFlight.withLock { $0 = { try database.transaction { $0.insert(Note(id: "1", title: "B")) } } }
        try await database.sync()
        let row = try #require(try database.stored("1"))
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == nil)
        #expect(try database.synced("1") == .null)
    }

    @Test func anIncrementDuringTheUploadIsNeverCountedTwice() async throws {
        let server = Uploader()
        let database = try Database(for: [Post.self], server: server, file: nil)
        try database.save(server: [serverRow("1", type: "Post", json: Data(#"{"id":"1","views":10}"#.utf8), tag: "01")])
        try database.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 11))) }
        server.inFlight.withLock { $0 = { try database.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 12))) } } }
        try await database.sync()
        // Our own upload comes back from the server on the next fetch.
        try database.save(server: [serverRow("1", type: "Post", json: Data(#"{"id":"1","views":11}"#.utf8), tag: "07")])
        #expect(try database.stored("1")?.value == json(#"{"id":"1","views":12}"#))
        #expect(try database.synced("1") == json(#"{"id":"1","views":11}"#))
    }
}
