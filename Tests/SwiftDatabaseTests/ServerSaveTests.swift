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

struct ServerSaveTests {
    let tag = Data([1, 2, 3])

    @Test func insertsServerValue() throws {
        let database = try Database(for: Post.self, url: nil)
        #expect(try database.save(downloaded: #"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag))
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A","views":0}"#))
        #expect(row.pending == nil)
        #expect(row.tag == "010203")
    }

    @Test func savesDataAndNumberIDs() throws {
        let database = try Database(url: nil)
        #expect(try database.save(downloaded: Data(#"{"id":42}"#.utf8), type: "Other", tag: Data(), partition: "zone"))
        let rows = try database.execute(#"SELECT type, partition, key, hex(tag) FROM "values""#)
        #expect(rows == [["Other", "zone", "42", ""]])
    }

    @Test func replacesValueInSync() throws {
        let database = try Database(for: Post.self, url: nil)
        try database.save(downloaded: #"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag)
        try database.save(downloaded: #"{"id":"1","title":"B","views":0}"#, type: "Post", tag: Data([9]))
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":0}"#))
        #expect(row.tag == "09")
    }

    @Test func keepsChangesFromBothSides() throws {
        let database = try Database(url: nil)
        try database.seed(synced: #"{"id":"1","title":"A","body":"x"}"#, local: #"{"id":"1","title":"B","body":"x"}"#)
        try database.save(downloaded: #"{"id":"1","title":"A","body":"y"}"#, type: "Note", tag: tag)
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","body":"y"}"#))
        // The local title is still unsynced, now measured against the server's latest value.
        let pending = try JSONDecoder().decode(JSONDifference.self, from: Data(#require(row.pending).utf8))
        #expect(json(#"{"id":"1","title":"A","body":"y"}"#)?.applying(pending) == row.value)
    }

    @Test func conflictsKeepTheMergeStrategySide() throws {
        let database = try Database(url: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"Ours"}"#)
        try database.save(downloaded: #"{"id":"1","title":"Theirs"}"#, type: "Note", tag: tag)
        #expect(try database.row("1").value == json(#"{"id":"1","title":"Ours"}"#))

        database.mergeStrategy = .theirs
        try database.seed(synced: #"{"id":"2","title":"A"}"#, local: #"{"id":"2","title":"Ours"}"#)
        try database.save(downloaded: #"{"id":"2","title":"Theirs"}"#, type: "Note", tag: tag)
        let row = try database.row("2")
        #expect(row.value == json(#"{"id":"2","title":"Theirs"}"#))
        #expect(row.pending == nil)
    }

    @Test func registeredTypesMergeByTheirMergeableRules() throws {
        let synced = #"{"id":"1","title":"A","views":10}"#
        let local = #"{"id":"1","title":"A","views":12}"#
        let server = #"{"id":"1","title":"A","views":15,"extra":true}"#

        let registered = try Database(for: Post.self, url: nil)
        try registered.seed(synced: synced, local: local, type: "Post")
        try registered.save(downloaded: server, type: "Post", tag: tag)
        // Views sums both sides' changes, and the key `Post` does not know survives.
        #expect(try registered.row("1").value == json(#"{"id":"1","title":"A","views":17,"extra":true}"#))

        let unregistered = try Database(url: nil)
        try unregistered.seed(synced: synced, local: local, type: "Post")
        try unregistered.save(downloaded: server, type: "Post", tag: tag)
        #expect(try unregistered.row("1").value == json(#"{"id":"1","title":"A","views":12,"extra":true}"#))
    }

    @Test func localDeletionStands() throws {
        let database = try Database(url: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: nil)
        try database.save(downloaded: #"{"id":"1","title":"B"}"#, type: "Note", tag: tag)
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(row.pending != nil)
        #expect(row.tag == "010203")
    }

    @Test func unreadableLocalChangesKeepTheServer() throws {
        let database = try Database(url: nil)
        try database.execute(#"INSERT INTO "values" (type, key, value, pending) VALUES ('Note', '1', '{"id":"1"}', 'garbage')"#)
        #expect(try database.save(downloaded: #"{"id":"1","title":"B"}"#, type: "Note", tag: tag))
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.pending == nil)
    }

    @Test func rejectsInvalidJSONAndMissingID() throws {
        let database = try Database(url: nil)
        #expect(try database.save(downloaded: "not json", type: "Note", tag: tag) == false)
        #expect(try database.save(downloaded: #"{"title":"A"}"#, type: "Note", tag: tag) == false)
        #expect(try database.save(downloaded: #"{"id":{"nested":1}}"#, type: "Note", tag: tag) == false)
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func storesValuesTheTypeCannotRead() throws {
        let database = try Database(for: V1.Item.self, url: nil)
        #expect(try database.save(downloaded: #"{"id":"1","name":5}"#, type: "Item", tag: tag))
        #expect(try database.row("1").value == json(#"{"id":"1","name":5}"#))
    }
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}

private extension Database {
    /// The stored value, pending difference and tag in hex for `key`.
    func row(_ key: String) throws -> (value: JSONRepresentation?, pending: String?, tag: String?) {
        let row = try #require(execute(#"SELECT value, pending, hex(tag) FROM "values" WHERE key = ?"#, [key]).first)
        return (row[0].flatMap(JSONRepresentation.init(text:)), row[1], row[2])
    }

    /// Stores `local` as a value with unsynced changes from `synced`, or a local deletion when `local` is `nil`.
    func seed(synced: String, local: String?, type: String = "Note") throws {
        let base = try #require(JSONRepresentation(text: synced))
        let ours = try local.map { try #require(JSONRepresentation(text: $0)) }
        let pending = String(decoding: try JSONEncoder().encode((ours ?? .null).difference(from: base)), as: UTF8.self)
        let key = try #require(base["id"].map { if case .string(let text) = $0 { text } else { "" } })
        try execute(
            #"INSERT OR REPLACE INTO "values" (type, key, value, pending) VALUES (?, ?, ?, ?)"#,
            [type, key, ours?.description, pending]
        )
    }
}
