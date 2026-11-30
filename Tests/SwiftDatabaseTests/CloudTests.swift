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

private struct Note: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var body: String
}

/// A server that behaves like a real one: every record has a version, a change is accepted only when it carries the
/// record's current tag, and a fetch reports every insertion and deletion since a sequence number.
private final class FakeCloud: SyncableServer {
    struct Record {
        /// The record's JSON, or `nil` once deleted.
        var json: Data?
        var version: Int
        /// When the record last changed, in the server's order of changes.
        var sequence: Int
    }

    struct State {
        var records: [Database.Row.ID: Record] = [:]
        var sequence = 0
        var fetches = 0
        var sends = 0
    }

    let state = Mutex(State())

    static func tag(_ version: Int) -> Data { Data("v\(version)".utf8) }

    func fetch(since token: Int?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], Int) throws -> Void) async throws {
        guard let storage else { return }
        let (changes, latest) = state.withLock { state -> ([Database.Change], Int) in
            state.fetches += 1
            let changed = state.records.filter { $0.key.store == storage && $0.value.sequence > (token ?? 0) }
                .sorted { $0.value.sequence < $1.value.sequence }
            let changes = changed.map { id, record -> Database.Change in
                if let json = record.json {
                    return .insert(type: id.type, key: id.key, store: storage, json: json, tag: FakeCloud.tag(record.version))
                }
                return .remove(type: id.type, key: id.key, store: storage)
            }
            return (changes, state.sequence)
        }
        try batch(changes, latest)
    }

    func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        let accepted = state.withLock { state -> [Database.Row.ID: Data?] in
            state.sends += 1
            var accepted: [Database.Row.ID: Data?] = [:]
            for change in changes {
                let id = change.row.id
                let current = state.records[id]
                let currentTag = current.flatMap { $0.json == nil ? nil : FakeCloud.tag($0.version) }
                // A stale tag means someone else changed the record first.
                guard change.row.tag == currentTag else { continue }
                state.sequence += 1
                let version = (current?.version ?? 0) + 1
                switch change {
                case .insert(let row):
                    state.records[id] = Record(json: row.json, version: version, sequence: state.sequence)
                    accepted.updateValue(FakeCloud.tag(version), forKey: id)
                case .remove:
                    state.records[id] = Record(json: nil, version: version, sequence: state.sequence)
                    accepted.updateValue(nil, forKey: id)
                }
            }
            return accepted
        }
        try batch(accepted)
    }

    /// The server's live value for `key` of `type`, or `nil` when missing or deleted.
    func value(_ key: String, type: String = "Note", store: Database.Storage = .default) -> JSONRepresentation? {
        state.withLock { $0.records[Database.Row.ID(type: type, key: key, store: store)]?.json }.flatMap(JSONRepresentation.init(data:))
    }
}

private extension Database {
    /// A device: a database in memory that syncs with `cloud`.
    static func device(_ cloud: FakeCloud) throws -> Database {
        try Database(for: [Note.self, Post.self], root: nil, server: cloud)
    }

    /// The stored value for `key`, or `nil` when there is no value.
    func value(_ key: String, store: Database.Storage = .default) throws -> JSONRepresentation? {
        try execute(#"SELECT value FROM "values" WHERE key = ?"#, [key], in: store).first?[0].flatMap(JSONRepresentation.init(text:))
    }
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}

private func note(_ title: String, _ body: String = "") -> Note {
    Note(id: "1", title: title, body: body)
}

/// Two devices syncing through one server, as a real app does.
struct CloudTests {
    // MARK: One device

    @Test func uploadsAndConfirmsANewValue() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("A"))])
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try device.pending(in: .default).isEmpty)
    }

    @Test func itsOwnUploadComingBackChangesNothing() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("A"))])
        try await device.sync()
        try await device.sync()
        #expect(try device.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try device.pending(in: .default).isEmpty)
        #expect(cloud.state.withLock { $0.records.count } == 1)
    }

    @Test func aSecondSyncWithNothingNewSendsNothing() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("A"))])
        try await device.sync()
        try await device.sync()
        #expect(cloud.state.withLock { $0.sends } == 1)
        #expect(cloud.state.withLock { $0.fetches } == 2)
    }

    @Test func editsAndRemovalsReachTheServer() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("A"))])
        try await device.sync()
        try device.save([.insert(note("B"))])
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"B","body":""}"#))
        try device.save([.remove(note("B"))])
        try await device.sync()
        #expect(cloud.value("1") == nil)
        #expect(try device.value("1") == nil)
        #expect(try device.pending(in: .default).isEmpty)
    }

    @Test func aValueCreatedAndRemovedBeforeSyncingNeverReachesTheServer() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("A"))])
        try device.save([.remove(note("A"))])
        try await device.sync()
        #expect(cloud.state.withLock { $0.records.isEmpty && $0.sends == 0 })
    }

    @Test func overlappingSyncsEndInSync() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("A")), .insert(Note(id: "2", title: "B", body: ""))])
        async let first: Void = device.sync()
        async let second: Void = device.sync()
        _ = try await (first, second)
        try await device.sync()
        #expect(try device.pending(in: .default).isEmpty)
        #expect(cloud.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(cloud.value("2") == json(#"{"id":"2","title":"B","body":""}"#))
    }

    @Test func storesSyncSeparately() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("Home")), .insert(note("Work"), store: "work")])
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"Home","body":""}"#))
        #expect(cloud.value("1", store: "work") == json(#"{"id":"1","title":"Work","body":""}"#))

        let other = try Database.device(cloud)
        try await other.sync(in: "work")
        #expect(try other.value("1", store: "work") == json(#"{"id":"1","title":"Work","body":""}"#))
        #expect(try other.value("1") == nil)
    }

    // MARK: Two devices

    @Test func aValueCreatedOnOneDeviceReachesTheOther() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(note("A"))])
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try b.pending(in: .default).isEmpty)
    }

    @Test func aRemovalOnOneDeviceReachesTheOther() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(note("A"))])
        try await a.sync()
        try await b.sync()
        try a.save([.remove(note("A"))])
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == nil)
    }

    @Test func editsToDifferentPropertiesBothSurvive() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(note("T", "B"))])
        try await a.sync()
        try await b.sync()
        try a.save([.insert(note("Title from A", "B"))])
        try b.save([.insert(note("T", "Body from B"))])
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
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(note("T"))])
        try await a.sync()
        try await b.sync()
        try a.save([.insert(note("A"))])
        try b.save([.insert(note("B"))])
        try await a.sync()
        // B's sync fetches A's title first, keeps its own (`.ours`), and sends it with the fresh tag.
        try await b.sync()
        try await a.sync()
        #expect(try a.value("1") == json(#"{"id":"1","title":"B","body":""}"#))
        #expect(cloud.value("1") == json(#"{"id":"1","title":"B","body":""}"#))
        #expect(try a.pending(in: .default).isEmpty)
        #expect(try b.pending(in: .default).isEmpty)
    }

    @Test func incrementsOnBothDevicesAddUp() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(Post(id: "1", views: Count(rawValue: 10)))])
        try await a.sync()
        try await b.sync()
        try a.save([.insert(Post(id: "1", views: Count(rawValue: 11)))])
        try b.save([.insert(Post(id: "1", views: Count(rawValue: 12)))])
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
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(Post(id: "1", views: Count(rawValue: 10)))])
        try await a.sync()
        try await b.sync()
        try a.save([.insert(Post(id: "1", views: Count(rawValue: 11)))])
        try await a.sync()
        // A's earlier upload comes back on the next fetch, while this increment is still pending.
        try a.save([.insert(Post(id: "1", views: Count(rawValue: 12)))])
        try await a.sync()
        try await b.sync()
        let total = json(#"{"id":"1","views":12}"#)
        #expect(try a.value("1") == total)
        #expect(try b.value("1") == total)
    }

    @Test func aRemovalWinsOverAnEditWhenTheRemovalSyncsFirst() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(note("T"))])
        try await a.sync()
        try await b.sync()
        try a.save([.remove(note("T"))])
        try b.save([.insert(note("Edited"))])
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == nil)
        #expect(cloud.value("1") == nil)
        #expect(try b.pending(in: .default).isEmpty)
    }

    @Test func aRemovalWinsOverAnEditWhenTheEditSyncsFirst() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(note("T"))])
        try await a.sync()
        try await b.sync()
        try a.save([.remove(note("T"))])
        try b.save([.insert(note("Edited"))])
        try await b.sync()
        try await a.sync()
        try await b.sync()
        #expect(try a.value("1") == nil)
        #expect(try b.value("1") == nil)
        #expect(cloud.value("1") == nil)
    }

    @Test func aValueRemovedAndRecreatedReachesTheOtherDevice() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try Database.device(cloud), try Database.device(cloud))
        try a.save([.insert(note("First"))])
        try await a.sync()
        try await b.sync()
        try a.save([.remove(note("First"))])
        try await a.sync()
        try a.save([.insert(note("Second"))])
        try await a.sync()
        try await b.sync()
        #expect(try b.value("1") == json(#"{"id":"1","title":"Second","body":""}"#))
        #expect(cloud.value("1") == json(#"{"id":"1","title":"Second","body":""}"#))
    }

    @Test func aDeviceThatForgetsTheServerUploadsEverythingAgain() async throws {
        let cloud = FakeCloud()
        let device = try Database.device(cloud)
        try device.save([.insert(note("A"))])
        try await device.sync()
        // As after CloudKit's encrypted data reset: the server starts empty.
        cloud.state.withLock { $0 = FakeCloud.State() }
        try device.removeAll(keepingValues: true)
        try await device.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"A","body":""}"#))
        #expect(try device.pending(in: .default).isEmpty)
    }
}
