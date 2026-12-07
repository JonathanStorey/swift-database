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

private struct Memo: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var body: String
}

/// A server that behaves like a real one, with records of its own: every record has a version, a change is accepted
/// only when it carries the record's current version, and a fetch reports every insertion and deletion since a
/// sequence number.
private final class FakeCloud: SyncableServer {
    typealias Zone = String?
    typealias Identifier = Database<FakeCloud>.Snapshot.ID
    typealias Token = Int
    typealias Snapshot = Database<FakeCloud>.Snapshot

    /// One record as the server keeps it.
    struct Record: Sendable {
        var id: Identifier
        /// The record's JSON, or `nil` once deleted.
        var json: Data?
        /// The version the record had when it was read, `0` for a new one.
        var version: Int
        /// When the record last changed, in the server's order of changes.
        var sequence = 0
    }

    struct State {
        var records: [Identifier: Record] = [:]
        var sequence = 0
        var fetches = 0
        var sends = 0
    }

    let state = Mutex(State())

    /// The record that sends `row`.
    func record(for row: Snapshot) -> Record {
        Record(id: row.id, json: row.json, version: row.tag.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0)
    }

    /// The row `record` brings.
    func row(from record: Record) -> Snapshot {
        Snapshot(id: record.id, json: record.json, tag: record.json == nil ? nil : Data(String(record.version).utf8))
    }

    func fetchChanges(into session: Database<FakeCloud>.Session) async throws {
        let token = try session.token()
        let (records, latest) = state.withLock { state in
            state.fetches += 1
            let records = state.records.values.filter { $0.sequence > (token ?? 0) }.sorted { $0.sequence < $1.sequence }
            return (records, state.sequence)
        }
        let rows = records.map(row(from:))
        try session.transaction { batch in
            for row in rows { batch.merge(snapshot: row) }
            batch.save(token: latest)
        }
    }

    func sendChanges(from session: Database<FakeCloud>.Session) async throws {
        let records = try session.pending().map(record(for:))
        guard !records.isEmpty else { return }
        let saved = state.withLock { state in
            state.sends += 1
            var saved: [Record] = []
            for record in records {
                let current = state.records[record.id]
                let version = current.flatMap { $0.json == nil ? nil : $0.version } ?? 0
                // A stale version means someone else changed the record first.
                guard record.version == version else { continue }
                state.sequence += 1
                let new = Record(id: record.id, json: record.json, version: (current?.version ?? 0) + 1, sequence: state.sequence)
                state.records[record.id] = new
                saved.append(new)
            }
            return saved
        }
        let accepted = saved.map(row(from:))
        try session.transaction { batch in
            for row in accepted { batch.rebase(snapshot: row) }
        }
    }

    /// The server's live value for `key` of `type` in `zone`, or `nil` when missing or deleted.
    func value(_ key: String, type: String = "Memo", in zone: String? = nil) -> JSONRepresentation? {
        state.withLock { $0.records[Identifier(type: type, id: key, zone: zone)]?.json }.flatMap(JSONRepresentation.init(data:))
    }
}

/// A device: a database in memory that syncs with `cloud`.
private func makeDevice(_ cloud: FakeCloud) throws -> Database<FakeCloud> {
    try Database(for: [Memo.self, Post.self], server: cloud, file: nil)
}

private extension Database {
    /// The stored value whose id is `key`, or `nil` when there is no value.
    func value(_ key: String) throws -> JSONRepresentation? {
        try text(#"SELECT value FROM "values" WHERE id ->> '$.id' = ?"#, [key]).first?[0].flatMap(JSONRepresentation.init(text:))
    }
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}

private func note(_ title: String, _ body: String = "") -> Memo {
    Memo(id: "1", title: title, body: body)
}

/// Two devices syncing through one server, as a real app does.
struct CloudTests {
    // MARK: One device

    @Test func uploadsAndConfirmsANewValue() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert(note("A")) }
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try device.pending().isEmpty)
    }

    @Test func itsOwnUploadComingBackChangesNothing() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert(note("A")) }
        try await device.sync()
        try await device.sync()
        #expect(try device.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try device.pending().isEmpty)
        #expect(cloud.state.withLock { $0.records.count } == 1)
    }

    @Test func aSecondSyncWithNothingNewSendsNothing() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert(note("A")) }
        try await device.sync()
        try await device.sync()
        #expect(cloud.state.withLock { $0.sends } == 1)
        #expect(cloud.state.withLock { $0.fetches } == 2)
    }

    @Test func editsAndRemovalsReachTheServer() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert(note("A")) }
        try await device.sync()
        try device.transaction { $0.insert(note("B")) }
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"B","body":""}"#))
        try device.transaction { $0.delete(note("B")) }
        try await device.sync()
        #expect(cloud.value("1") == nil)
        #expect(try device.value("1") == nil)
        #expect(try device.pending().isEmpty)
    }

    @Test func aValueCreatedAndRemovedBeforeSyncingNeverReachesTheServer() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert(note("A")) }
        try device.transaction { $0.delete(note("A")) }
        try await device.sync()
        #expect(cloud.state.withLock { $0.records.isEmpty && $0.sends == 0 })
    }

    @Test func overlappingSyncsEndInSync() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert([note("A"), Memo(id: "2", title: "B", body: "")]) }
        async let first: Void = device.sync()
        async let second: Void = device.sync()
        _ = try await (first, second)
        try await device.sync()
        #expect(try device.pending().isEmpty)
        #expect(cloud.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(cloud.value("2") == json(#"{"id":"2","title":"B","body":""}"#))
    }

    @Test func zonesSyncTogether() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert(note("Home")) }
        try device.transaction { $0.insert(note("Work"), in: "work") }
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"Home","body":""}"#))
        #expect(cloud.value("1", in: "work") == json(#"{"id":"1","title":"Work","body":""}"#))

        let other = try makeDevice(cloud)
        try await other.sync()
        #expect(try other.fetch(Memo.self, id: "1", in: "work") == note("Work"))
        try other.transaction { $0.delete(zone: "work") }
        #expect(try other.fetch(Memo.self, id: "1", in: "work") == nil)
        #expect(try other.fetch(Memo.self, id: "1") == note("Home"))
        #expect(try other.pending().count == 1, "A synced value's deletion is sent.")
    }

    // MARK: Two devices

    @Test func aValueCreatedOnOneDeviceReachesTheOther() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("A")) }
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try b.pending().isEmpty)
    }

    @Test func aRemovalOnOneDeviceReachesTheOther() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("A")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.delete(note("A")) }
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == nil)
    }

    @Test func editsToDifferentPropertiesBothSurvive() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("T", "B")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(note("Title from A", "B")) }
        try b.transaction { $0.insert(note("T", "Body from B")) }
        try await a.sync()
        try await b.sync()
        try await a.sync()
        let both = json(#"{"id":"1","title":"Title from A","body":"Body from B"}"#)
        #expect(try a.value("1") == both)
        #expect(try b.value("1") == both)
        #expect(cloud.value("1") == both)
    }

    @Test func conflictingEditsKeepTheLastSyncersSideByDefault() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("T")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(note("A")) }
        try b.transaction { $0.insert(note("B")) }
        try await a.sync()
        // B's sync fetches A's title first, keeps its own (`.ours`), and sends it with the fresh tag.
        try await b.sync()
        try await a.sync()
        #expect(try a.value("1") == json(#"{"id":"1","title":"B","body":""}"#))
        #expect(cloud.value("1") == json(#"{"id":"1","title":"B","body":""}"#))
        #expect(try a.pending().isEmpty)
        #expect(try b.pending().isEmpty)
    }

    @Test func incrementsOnBothDevicesAddUp() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 10))) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 11))) }
        try b.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 12))) }
        try await a.sync()
        try await b.sync()
        try await a.sync()
        let total = json(#"{"id":"1","views":13}"#)
        #expect(try a.value("1") == total)
        #expect(try b.value("1") == total)
        #expect(cloud.value("1", type: "Post") == total)
    }

    @Test func repeatedIncrementsAreCountedOnce() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 10))) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 11))) }
        try await a.sync()
        // A's earlier upload comes back on the next fetch, while this increment is still pending.
        try a.transaction { $0.insert(Post(id: "1", views: Count(rawValue: 12))) }
        try await a.sync()
        try await b.sync()
        let total = json(#"{"id":"1","views":12}"#)
        #expect(try a.value("1") == total)
        #expect(try b.value("1") == total)
    }

    @Test func aRemovalWinsOverAnEditWhenTheRemovalSyncsFirst() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("T")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.delete(note("T")) }
        try b.transaction { $0.insert(note("Edited")) }
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == nil)
        #expect(cloud.value("1") == nil)
        #expect(try b.pending().isEmpty)
    }

    @Test func aRemovalWinsOverAnEditWhenTheEditSyncsFirst() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("T")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.delete(note("T")) }
        try b.transaction { $0.insert(note("Edited")) }
        try await b.sync()
        try await a.sync()
        try await b.sync()
        #expect(try a.value("1") == nil)
        #expect(try b.value("1") == nil)
        #expect(cloud.value("1") == nil)
    }

    @Test func aValueRemovedAndRecreatedReachesTheOtherDevice() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("First")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.delete(note("First")) }
        try await a.sync()
        try a.transaction { $0.insert(note("Second")) }
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == json(#"{"id":"1","title":"Second","body":""}"#))
        #expect(cloud.value("1") == json(#"{"id":"1","title":"Second","body":""}"#))
    }

    @Test func aDeviceThatForgetsTheServerUploadsEverythingAgain() async throws {
        let cloud = FakeCloud()
        let device = try makeDevice(cloud)
        try device.transaction { $0.insert(note("A")) }
        try await device.sync()
        // As after CloudKit's encrypted data reset: the server starts empty.
        cloud.state.withLock { $0 = FakeCloud.State() }
        try Database<FakeCloud>.Session(database: device).transaction { batch in
            batch.rebaseAll()
            batch.save(token: nil)
        }
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try device.pending().isEmpty)
    }
}
