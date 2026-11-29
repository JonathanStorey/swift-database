import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A counter that merges by adding both sides' changes.
private struct Views: RawRepresentable, Codable, Equatable, Sendable, Mergeable {
    var rawValue: Int

    func merging(with theirs: Views, from base: Views) throws(MergeConflict) -> Views {
        try merging(with: theirs, from: base, using: .rawValue(.sum()))
    }
}

private struct Post: Codable, Sendable {
    var id: String
    var title: String
    var views: Views
}

private struct Note: Codable, Identifiable {
    var id: String
    var title: String
}

struct SaveTests {
    let tag = Data([1, 2, 3])

    // MARK: Server

    @Test func insertsServerValue() throws {
        let database = try Database(for: Post.self, store: .inMemory)
        try database.save(server: [server(#"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A","views":0}"#))
        #expect(row.revert == nil)
        #expect(row.tag == "010203")
    }

    @Test func savesPartitionAndEmptyTag() throws {
        let database = try Database(store: .inMemory)
        try database.save(server: [.insert(type: "Other", key: "42", in: "zone", json: Data(#"{"id":42}"#.utf8), tag: Data())])
        #expect(try database.execute(#"SELECT type, key, hex(tag) FROM "values""#, in: "zone") == [["Other", "42", ""]])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func replacesValueInSync() throws {
        let database = try Database(for: Post.self, store: .inMemory)
        try database.save(server: [server(#"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag)])
        try database.save(server: [server(#"{"id":"1","title":"B","views":0}"#, type: "Post", tag: Data([9]))])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":0}"#))
        #expect(row.tag == "09")
    }

    @Test func keepsChangesFromBothSides() throws {
        let database = try Database(store: .inMemory)
        try database.seed(synced: #"{"id":"1","title":"A","body":"x"}"#, local: #"{"id":"1","title":"B","body":"x"}"#)
        try database.save(server: [server(#"{"id":"1","title":"A","body":"y"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","body":"y"}"#))
        // The local title is still unsynced, now measured against the server's latest value.
        #expect(try synced(row) == json(#"{"id":"1","title":"A","body":"y"}"#))
    }

    @Test func conflictsKeepTheMergeStrategySide() throws {
        let database = try Database(store: .inMemory)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"Ours"}"#)
        try database.save(server: [server(#"{"id":"1","title":"Theirs"}"#, tag: tag)])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"Ours"}"#))

        database.mergeStrategy = .theirs
        try database.seed(synced: #"{"id":"2","title":"A"}"#, local: #"{"id":"2","title":"Ours"}"#)
        try database.save(server: [server(#"{"id":"2","title":"Theirs"}"#, tag: tag)])
        let row = try database.row("2")
        #expect(row.value == json(#"{"id":"2","title":"Theirs"}"#))
        #expect(row.revert == nil)
    }

    @Test func registeredTypesMergeByTheirMergeableRules() throws {
        let synced = #"{"id":"1","title":"A","views":10}"#
        let local = #"{"id":"1","title":"A","views":12}"#
        let theirs = #"{"id":"1","title":"A","views":15,"extra":true}"#

        let registered = try Database(for: Post.self, store: .inMemory)
        try registered.seed(synced: synced, local: local, type: "Post")
        try registered.save(server: [server(theirs, type: "Post", tag: tag)])
        // Views sums both sides' changes, and the key `Post` does not know survives.
        #expect(try registered.row("1").value == json(#"{"id":"1","title":"A","views":17,"extra":true}"#))

        let unregistered = try Database(store: .inMemory)
        try unregistered.seed(synced: synced, local: local, type: "Post")
        try unregistered.save(server: [server(theirs, type: "Post", tag: tag)])
        #expect(try unregistered.row("1").value == json(#"{"id":"1","title":"A","views":12,"extra":true}"#))
    }

    @Test func localDeletionStands() throws {
        let database = try Database(store: .inMemory)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: nil)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == "010203")
    }

    @Test func unreadableLocalChangesKeepTheServer() throws {
        let database = try Database(store: .inMemory)
        try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', '1', '{"id":"1"}', 'garbage')"#)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.revert == nil)
    }

    @Test func storesInvalidJSONAndValuesTheTypeCannotRead() throws {
        let database = try Database(for: V1.Item.self, store: .inMemory)
        try database.save(server: [
            server(#"{"id":"1","name":5}"#, type: "Item", tag: tag),
            .insert(type: "Item", key: "2", json: Data("not json".utf8), tag: tag),
        ])
        #expect(try database.row("1").value == json(#"{"id":"1","name":5}"#))
        #expect(try database.execute(#"SELECT value FROM "values" WHERE key = '2'"#) == [["not json"]])
    }

    @Test func serverRemovalWinsOverLocalChanges() throws {
        let database = try Database(store: .inMemory)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"B"}"#)
        try database.save(server: [.remove(type: "Note", key: "1")])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    // MARK: App

    @Test func appInsertIsPendingFromNothing() throws {
        let database = try Database(store: .inMemory)
        try database.save([.insert(Note(id: "1", title: "A"))])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == nil)
    }

    @Test func appEditKeepsTagAndMeasuresFromSynced() throws {
        let database = try Database(store: .inMemory)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save([.insert(Note(id: "1", title: "B"))])
        var row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
        #expect(row.tag == "010203")

        // Editing back to the synced value leaves nothing pending.
        try database.save([.insert(Note(id: "1", title: "A"))])
        row = try database.row("1")
        #expect(row.revert == nil)
    }

    @Test func appRemovalOfUnsyncedValueDeletesIt() throws {
        let database = try Database(store: .inMemory)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try database.save([.remove(Note(id: "1", title: "A"))])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func appRemovalOfSyncedValueLeavesDeletion() throws {
        let database = try Database(store: .inMemory)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save([.remove(Note(id: "1", title: "stale"))])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
        #expect(row.tag == "010203")
    }

    // MARK: Pending changes

    @Test func pendingChangesListInsertionsAndRemovals() throws {
        let database = try Database(store: .inMemory)
        try database.save(server: [server(#"{"id":"2","title":"A"}"#, tag: tag)])
        try database.save([.insert(Note(id: "1", title: "A")), .remove(Note(id: "2", title: "A"))])
        let changes = try database.pendingChanges().sorted { $0.row.id.key < $1.row.id.key }
        #expect(changes.count == 2)
        guard case .insert(let inserted) = changes[0], case .remove(let removed) = changes[1] else {
            Issue.record("expected an insertion and a removal"); return
        }
        #expect(inserted.isPending && inserted.tag == nil)
        #expect(removed.isPending && removed.tag == tag && removed.id.partition == nil)
    }

    @Test func pendingChangesHonorTheLimit() throws {
        let database = try Database(store: .inMemory)
        try database.save([.insert(Note(id: "1", title: "A")), .insert(Note(id: "2", title: "B"))])
        #expect(try database.pendingChanges(limit: 1).count == 1)
        #expect(try database.pendingChanges().count == 2)
    }

    @Test func confirmedInsertionStoresTagAndClearsRevert() throws {
        let database = try Database(store: .inMemory)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try database.save(server: database.pendingChanges().map { $0.tagged(tag) })
        let row = try database.row("1")
        #expect(row.revert == nil)
        #expect(row.tag == "010203")
        #expect(try database.pendingChanges().isEmpty)
    }

    @Test func confirmedInsertionKeepsLaterEdits() throws {
        let database = try Database(store: .inMemory)
        try database.save([.insert(Note(id: "1", title: "B"))])
        let sent = try database.pendingChanges()
        try database.save([.insert(Note(id: "1", title: "C"))])
        try database.save(server: sent.map { $0.tagged(tag) })
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"C"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == "010203")
    }

    @Test func confirmedRemovalDeletesTheRow() throws {
        let database = try Database(store: .inMemory)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save([.remove(Note(id: "1", title: "A"))])
        try database.save(server: database.pendingChanges())
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func confirmedRemovalKeepsAValueCreatedAgain() throws {
        let database = try Database(store: .inMemory)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save([.remove(Note(id: "1", title: "A"))])
        let sent = try database.pendingChanges()
        try database.save([.insert(Note(id: "1", title: "B"))])
        try database.save(server: sent)
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == nil)
    }
}

/// A server insertion whose key is the JSON's `"id"`.
private func server(_ text: String, type: String = "Note", tag: Data) -> Database.Change {
    let key = JSONRepresentation(text: text)?["id"]?.key ?? ""
    return .insert(type: type, key: key, json: Data(text.utf8), tag: tag)
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}

private extension Database.Change {
    /// This change with the server's new `tag` set on its row.
    func tagged(_ tag: Data) -> Self {
        var row = self.row
        row.tag = tag
        return switch self {
        case .insert: .insert(row)
        case .remove: .remove(row)
        }
    }
}

private extension Database {
    /// The stored value, revert difference and tag in hex for `key`.
    func row(_ key: String) throws -> (value: JSONRepresentation?, revert: String?, tag: String?) {
        let row = try #require(execute(
            #"SELECT value, revert, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END FROM "values" WHERE key = ?"#, [key]
        ).first)
        return (row[0].flatMap(JSONRepresentation.init(text:)), row[1], row[2])
    }

    /// Stores `local` as a value with unsynced changes from `synced`, or a local deletion when `local` is `nil`.
    func seed(synced: String, local: String?, type: String = "Note") throws {
        let base = try #require(JSONRepresentation(text: synced))
        let ours = try local.map { try #require(JSONRepresentation(text: $0)) }
        let revert = String(decoding: try JSONEncoder().encode(base.difference(from: ours ?? .null)), as: UTF8.self)
        let key = try #require(base["id"]?.key)
        try execute(
            #"INSERT OR REPLACE INTO "values" (type, key, value, revert) VALUES (?, ?, ?, ?)"#,
            [type, key, ours?.description, revert]
        )
    }
}

/// The value at the last sync for a stored `row`: its value with its revert applied, `null` for nothing.
private func synced(_ row: (value: JSONRepresentation?, revert: String?, tag: String?)) throws -> JSONRepresentation? {
    let value = row.value ?? .null
    guard let revert = row.revert else { return value }
    return value.applying(try JSONDecoder().decode(JSONDifference.self, from: Data(revert.utf8)))
}
