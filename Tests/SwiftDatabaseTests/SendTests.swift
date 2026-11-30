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

private struct Note: Codable, Identifiable {
    var id: String
    var title: String
}

/// A server that records what it is sent and accepts all of it with `tag`, or none of it.
private final class Uploader: SyncableServer {
    let tag: Data?
    let accepts: Bool
    /// Runs while the upload is in flight, before the server answers.
    let inFlight = Mutex<(@Sendable () throws -> Void)?>(nil)
    /// Each call, `"fetch"` or `"send"`, in order.
    let calls = Mutex<[String]>([])
    /// Everything handed to `send`, in order.
    let sent = Mutex<[Database.Change]>([])

    init(tag: Data? = Data([7]), accepts: Bool = true) {
        self.tag = tag
        self.accepts = accepts
    }

    func fetch(since token: Int?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Int) throws -> Void) async throws {
        guard storage != nil else { return }
        calls.withLock { $0.append("fetch") }
    }

    func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        calls.withLock { $0.append("send") }
        sent.withLock { $0 += changes }
        try inFlight.withLock { $0 }?()
        guard accepts else { return }
        try batch(Dictionary(changes.map { ($0.row.id, tag) }, uniquingKeysWith: { $1 }))
    }
}

private extension Database {
    /// The stored value, revert and tag in hex for `key`, or `nil` when there is no row.
    func row(_ key: String) throws -> (value: JSONRepresentation?, revert: String?, tag: String?)? {
        try execute(
            #"SELECT value, revert, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END FROM "values" WHERE key = ?"#, [key]
        ).first.map { ($0[0].flatMap(JSONRepresentation.init(text:)), $0[1], $0[2]) }
    }

    /// The value at the last sync for `key`: its value with its revert applied.
    func synced(_ key: String) throws -> JSONRepresentation? {
        guard let row = try row(key) else { return nil }
        let value = row.value ?? .null
        guard let revert = row.revert else { return value }
        return value.applying(try JSONDecoder().decode(JSONDifference.self, from: Data(revert.utf8)))
    }
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}

struct SendTests {
    @Test func fetchesBeforeSending() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        #expect(server.calls.withLock { $0 } == ["fetch", "send"])
    }

    @Test func sendsNothingWhenNothingIsPending() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try await database.sync()
        #expect(server.calls.withLock { $0 } == ["fetch"])
    }

    @Test func sendsPendingValuesWithTheirTags() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try database.save(server: [.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: Data([1]))])
        try database.save([.insert(Note(id: "1", title: "B")), .insert(Note(id: "2", title: "C"))])
        try await database.sync()
        let sent = server.sent.withLock { $0 }
        #expect(sent.map(\.row.id.key) == ["1", "2"])
        #expect(sent.map(\.row.tag) == [Data([1]), nil])
        #expect(sent.map { $0.row.json.flatMap(JSONRepresentation.init(data:)) } == [json(#"{"id":"1","title":"B"}"#), json(#"{"id":"2","title":"C"}"#)])
    }

    @Test func aConfirmedValueIsInSyncWithItsNewTag() async throws {
        let database = try Database(root: nil, server: Uploader())
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        let row = try #require(try database.row("1"))
        #expect(row.revert == nil)
        #expect(row.tag == "07")
        #expect(try database.pending(in: .default).isEmpty)
    }

    @Test func aServerWithoutTagsStillConfirms() async throws {
        let database = try Database(root: nil, server: Uploader(tag: nil))
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        let row = try #require(try database.row("1"))
        #expect(row.revert == nil)
        #expect(row.tag == nil)
    }

    @Test func aConfirmedRemovalLeavesNothing() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try database.save(server: [.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: Data([1]))])
        try database.save([.remove(Note(id: "1", title: "A"))])
        try await database.sync()
        let sent = try #require(server.sent.withLock { $0 }.first)
        #expect(sent == .remove(Database.Row(id: .init(type: "Note", key: "1"), json: nil, tag: Data([1]))))
        #expect(try database.row("1") == nil)
    }

    @Test func rejectedChangesStayPending() async throws {
        let database = try Database(root: nil, server: Uploader(accepts: false))
        try database.save([.insert(Note(id: "1", title: "A"))])
        try await database.sync()
        #expect(try database.pending(in: .default).count == 1)
        #expect(try database.row("1")?.tag == nil)
    }

    @Test func anEditDuringTheUploadStaysPendingAgainstWhatWasSent() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        server.inFlight.withLock { $0 = { try database.save([.insert(Note(id: "1", title: "B"))]) } }
        try await database.sync()
        let row = try #require(try database.row("1"))
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == "07")
        #expect(try database.synced("1") == json(#"{"id":"1","title":"A"}"#))
        #expect(try database.pending(in: .default).count == 1)
    }

    @Test func aRemovalDuringTheUploadIsSentNext() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"))])
        // Never synced, so the app's removal deletes the row outright, but the server is about to have it.
        server.inFlight.withLock { $0 = { try database.save([.remove(Note(id: "1", title: "A"))]) } }
        try await database.sync()
        let row = try #require(try database.row("1"))
        #expect(row.value == nil)
        #expect(row.tag == "07")
        #expect(try database.pending(in: .default) == [.remove(Database.Row(id: .init(type: "Note", key: "1"), json: nil, tag: Data([7])))])
    }

    @Test func aRecreationDuringARemovalsUploadIsSentAsNew() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try database.save(server: [.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: Data([1]))])
        try database.save([.remove(Note(id: "1", title: "A"))])
        server.inFlight.withLock { $0 = { try database.save([.insert(Note(id: "1", title: "B"))]) } }
        try await database.sync()
        let row = try #require(try database.row("1"))
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == nil)
        #expect(try database.synced("1") == .null)
    }

    @Test func anIncrementDuringTheUploadIsNeverCountedTwice() async throws {
        let server = Uploader()
        let database = try Database(for: [Post.self], root: nil, server: server)
        try database.save(server: [.insert(type: "Post", key: "1", store: .default, json: Data(#"{"id":"1","views":10}"#.utf8), tag: Data([1]))])
        try database.save([.insert(Post(id: "1", views: Count(rawValue: 11)))])
        server.inFlight.withLock { $0 = { try database.save([.insert(Post(id: "1", views: Count(rawValue: 12)))]) } }
        try await database.sync()
        // Our own upload comes back from the server on the next fetch.
        try database.save(server: [.insert(type: "Post", key: "1", store: .default, json: Data(#"{"id":"1","views":11}"#.utf8), tag: Data([7]))])
        #expect(try database.row("1")?.value == json(#"{"id":"1","views":12}"#))
        #expect(try database.synced("1") == json(#"{"id":"1","views":11}"#))
    }

    @Test func neverSendsInMemory() async throws {
        let server = Uploader()
        let database = try Database(root: nil, server: server)
        try database.save([.insert(Note(id: "1", title: "A"), store: .inMemory)])
        try await database.sync(in: .inMemory)
        #expect(server.sent.withLock { $0 }.isEmpty)
    }
}
