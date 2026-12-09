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
    static let defaultZone: String? = nil
    typealias Identifier = Database<FakeCloud>.Snapshot.ID
    typealias Token = Int
    /// The version of the record a value last synced as.
    typealias Tag = Int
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
        /// When the device that saved the record last modified its value, kept beside the JSON.
        var modified: Date? = nil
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
        Record(id: row.id, json: row.json, version: row.tag ?? 0, modified: row.modified)
    }

    /// The row `record` brings.
    func row(from record: Record) -> Snapshot {
        Snapshot(id: record.id, json: record.json, tag: record.json == nil ? nil : record.version, modified: record.modified)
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
                let new = Record(id: record.id, json: record.json, version: (current?.version ?? 0) + 1, sequence: state.sequence, modified: record.modified)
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

    @Test func aStaleEditSyncedLateLosesToANewerOne() async throws {
        let cloud = FakeCloud()
        let (phone, mac) = (try makeDevice(cloud), try makeDevice(cloud))
        try phone.transaction { $0.insert(note("A", "x")) }
        try await phone.sync()
        try await mac.sync()

        // The phone edits offline first. The Mac edits the same title later, and a body the phone left alone, and syncs.
        try phone.transaction { $0.insert(note("Phone", "x")) }
        try await Task.sleep(for: .milliseconds(20))
        try mac.transaction { $0.insert(note("Mac", "y")) }
        try await mac.sync()

        // When the phone comes back, the Mac's later title wins, and nothing is left to send.
        try await phone.sync()
        #expect(try phone.value("1") == json(#"{"id":"1","title":"Mac","body":"y"}"#))
        #expect(try phone.pending().isEmpty)
        #expect(cloud.value("1") == json(#"{"id":"1","title":"Mac","body":"y"}"#))
    }

    @Test func aNewerEditSyncedLateWins() async throws {
        let cloud = FakeCloud()
        let (phone, mac) = (try makeDevice(cloud), try makeDevice(cloud))
        try phone.transaction { $0.insert(note("A", "x")) }
        try await phone.sync()
        try await mac.sync()

        // The Mac edits and syncs first, then the phone edits the same title later and a body the Mac left alone.
        try mac.transaction { $0.insert(note("Mac", "x")) }
        try await mac.sync()
        try await Task.sleep(for: .milliseconds(20))
        try phone.transaction { $0.insert(note("Phone", "y")) }

        // The phone's later title wins, goes up in the same sync, and reaches the Mac.
        try await phone.sync()
        #expect(cloud.value("1") == json(#"{"id":"1","title":"Phone","body":"y"}"#))
        try await mac.sync()
        #expect(try mac.value("1") == json(#"{"id":"1","title":"Phone","body":"y"}"#))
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

    @Test func conflictingEditsKeepTheLaterEdit() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try makeDevice(cloud), try makeDevice(cloud))
        try a.transaction { $0.insert(note("T")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(note("A")) }
        try b.transaction { $0.insert(note("B")) }
        try await a.sync()
        // B's sync fetches A's title first, keeps its own, which it modified later, and sends it with the fresh tag.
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

/// References between two devices syncing through one server: every device ends with the same references, and none
/// outlives its value.
struct CloudReferenceTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    /// A device whose values hold references.
    private func device(_ cloud: FakeCloud) throws -> Database<FakeCloud> {
        try Database(for: [Note.self, Tag.self, Folder.self], server: cloud, file: nil)
    }

    /// Every reference `device` saved, not counting removals waiting to be sent.
    private func references(on device: Database<FakeCloud>) throws -> [Relationship.Reference] {
        try device.text(#"SELECT value FROM "values" WHERE id ->> '$.type' = 'Reference' AND value IS NOT NULL"#)
            .compactMap { $0[0] }
            .map { try JSONDecoder().decode(Relationship.Reference.self, from: Data($0.utf8)) }
    }

    /// How many references the server holds.
    private func references(on cloud: FakeCloud) -> Int {
        cloud.state.withLock { $0.records.values.count { $0.id.type == "Reference" && $0.json != nil } }
    }

    @Test func aReferenceReachesTheOtherDevice() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try device(cloud), try device(cloud))
        try a.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        try await a.sync()
        try await b.sync()
        #expect(try b.fetch(Note.self, id: "n1").map { $0.tags.ids } == [1])
    }

    @Test func aTagAddedToANoteDeletedElsewhereGoesEverywhere() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try device(cloud), try device(cloud))
        try a.transaction { $0.insert(Note(id: "n1")) }
        try await a.sync()
        try await b.sync()
        // Each works offline: a deletes the note while b tags it, and b's tag reaches the server first.
        try a.transaction { $0.delete(Note.self, id: "n1") }
        try b.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        try await b.sync()
        try await a.sync()
        try await b.sync()
        #expect(try references(on: a).isEmpty, "a received the reference after deleting its note, and deleted it.")
        #expect(try references(on: b).isEmpty)
        #expect(references(on: cloud) == 0)
        #expect(try a.fetch(Tag.self, id: 1) != nil && b.fetch(Tag.self, id: 1) != nil, "A sync never cascades.")
    }

    @Test func twoDevicesMovingANoteKeepTheLaterFolder() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try device(cloud), try device(cloud))
        try a.transaction { $0.insert(Note(id: "n1"), into: Folder(id: "f0"), at: \.notes) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(Note(id: "n1"), into: Folder(id: "f1"), at: \.notes) }
        try b.transaction { $0.insert(Note(id: "n1"), into: Folder(id: "f2"), at: \.notes) }
        try await a.sync()
        try await b.sync()
        try await a.sync()
        for device in [a, b] {
            #expect(try device.fetch(Note.self, id: "n1")?.folder.id == "f2")
            #expect(try device.fetch(Folder.self, id: "f1")?.notes.isEmpty == true)
            #expect(try references(on: device).count == 1)
        }
        #expect(references(on: cloud) == 1)
    }

    @Test func bothDevicesAddingOneTagKeepTheLaterPlace() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try device(cloud), try device(cloud))
        try a.transaction { $0.insert(Note(id: "n1")) }
        try await a.sync()
        try await b.sync()
        // b tags the note first, then a adds another tag and the same one, later, and syncs first.
        try b.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        try a.transaction { batch in
            batch.insert(Tag(id: 2), into: Note(id: "n1"), at: \.tags)
            batch.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags)
        }
        try await a.sync()
        try await b.sync()
        try await a.sync()
        for device in [a, b] {
            #expect(try device.fetch(Note.self, id: "n1").map { $0.tags.ids } == [2, 1])
            #expect(try references(on: device).count == 2)
        }
        let versions: [Int] = cloud.state.withLock { $0.records.values.filter { $0.id.type == "Reference" }.map(\.version) }
        #expect(versions == [1, 1], "b took the later place, so it sent nothing more.")
    }

    @Test func aMovedTagReachesTheOtherDevice() async throws {
        let cloud = FakeCloud()
        let (a, b) = (try device(cloud), try device(cloud))
        try a.transaction { batch in
            for id in [1, 2, 3] { batch.insert(Tag(id: id), into: Note(id: "n1"), at: \.tags) }
        }
        try await a.sync()
        try await b.sync()
        try a.transaction { batch in
            batch.remove(Tag(id: 1), from: Note(id: "n1"), at: \.tags)
            batch.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags)
        }
        try await a.sync()
        try await b.sync()
        #expect(try b.fetch(Note.self, id: "n1").map { $0.tags.ids } == [2, 3, 1])
        #expect(references(on: cloud) == 3, "Moved as one edit, not a deletion and a new reference.")
    }
}
