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

private struct Draft: Codable, Identifiable {
    var id: String
    var title: String
    var subtitle: String?
}

/// Every server body that is not a JSON object.
private let notObjects = ["", "not json", "{", "null", "[]", #"[{"id":"1"}]"#, #""text""#, "5", "true"]

struct SaveTests {
    let tag = Data([1, 2, 3])

    // MARK: Server

    @Test func insertsServerValue() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A","views":0}"#))
        #expect(row.revert == nil)
        #expect(row.tag == "010203")
    }

    @Test func savesStoreAndEmptyTag() throws {
        let database = try Database(root: nil)
        try database.save(server: [.insert(type: "Other", key: "42", store: "zone", json: Data(#"{"id":42}"#.utf8), tag: Data())])
        #expect(try database.execute(#"SELECT type, key, hex(tag) FROM "values""#, in: "zone") == [["Other", "42", ""]])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func replacesValueInSync() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag)])
        try database.save(server: [server(#"{"id":"1","title":"B","views":0}"#, type: "Post", tag: Data([9]))])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":0}"#))
        #expect(row.tag == "09")
    }

    @Test func keepsChangesFromBothSides() throws {
        let database = try Database(root: nil)
        try database.seed(synced: #"{"id":"1","title":"A","body":"x"}"#, local: #"{"id":"1","title":"B","body":"x"}"#)
        try database.save(server: [server(#"{"id":"1","title":"A","body":"y"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","body":"y"}"#))
        // The local title is still unsynced, now measured against the server's latest value.
        #expect(try synced(row) == json(#"{"id":"1","title":"A","body":"y"}"#))
    }

    @Test func conflictsKeepTheMergeStrategySide() throws {
        let database = try Database(root: nil)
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

        let registered = try Database(for: [Post.self], root: nil)
        try registered.seed(synced: synced, local: local, type: "Post")
        try registered.save(server: [server(theirs, type: "Post", tag: tag)])
        // Views sums both sides' changes, and the key `Post` does not know survives.
        #expect(try registered.row("1").value == json(#"{"id":"1","title":"A","views":17,"extra":true}"#))

        let unregistered = try Database(root: nil)
        try unregistered.seed(synced: synced, local: local, type: "Post")
        try unregistered.save(server: [server(theirs, type: "Post", tag: tag)])
        #expect(try unregistered.row("1").value == json(#"{"id":"1","title":"A","views":12,"extra":true}"#))
    }

    @Test func aServerValueEqualToOursEndsOurChangesWithoutMerging() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":12}"#, type: "Post")
        // Our upload coming back: a sum would count our +2 again and make 14.
        try database.save(server: [server(#"{"views":12,"title":"B","id":"1"}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":12}"#))
        #expect(row.revert == nil)
        #expect(row.tag == "010203")
    }

    @Test func localDeletionStands() throws {
        let database = try Database(root: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: nil)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == "010203")
    }

    @Test func unreadableLocalChangesKeepTheServer() throws {
        let database = try Database(root: nil)
        try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', '1', '{"id":"1"}', 'garbage')"#)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.revert == nil)
    }

    @Test func storesValuesTheTypeCannotRead() throws {
        let database = try Database(for: [V1.Item.self], root: nil)
        try database.save(server: [server(#"{"id":"1","name":5}"#, type: "Item", tag: tag)])
        #expect(try database.row("1").value == json(#"{"id":"1","name":5}"#))
    }

    @Test func serverRemovalWinsOverLocalChanges() throws {
        let database = try Database(root: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"B"}"#)
        try database.save(server: [.remove(type: "Note", key: "1", store: .default)])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    // MARK: App

    @Test func appInsertIsPendingFromNothing() throws {
        let database = try Database(root: nil)
        try database.save([.insert(Note(id: "1", title: "A"))])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == nil)
    }

    @Test func appEditKeepsTagAndMeasuresFromSynced() throws {
        let database = try Database(root: nil)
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
        let database = try Database(root: nil)
        try database.save([.insert(Note(id: "1", title: "A"))])
        try database.save([.remove(Note(id: "1", title: "A"))])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func appRemovalOfSyncedValueLeavesDeletion() throws {
        let database = try Database(root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save([.remove(Note(id: "1", title: "stale"))])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
        #expect(row.tag == "010203")
    }

    // MARK: Removing all

    @Test func removingAllButValuesMakesEveryValuePendingAsNew() throws {
        let database = try Database(root: nil)
        try database.save(server: [
            server(#"{"id":"1","title":"A"}"#, tag: tag),
            server(#"{"id":"2","title":"A"}"#, tag: tag),
            .insert(type: "Note", key: "4", store: .default, json: Data("oops".utf8), tag: tag),
        ])
        try database.save([.insert(Note(id: "1", title: "B")), .remove(Note(id: "2", title: "A"))])
        try database.execute(#"INSERT INTO "values" (type, key, tag, value) VALUES ('Note', '3', X'01', 'oops')"#)

        try database.removeAll(keepingValues: true, in: .default)
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == nil)
        #expect(try database.execute(#"SELECT key FROM "values""#) == [["1"]])
    }

    // MARK: Bad server data

    @Test func keepsOnlyTheTagOfServerBodiesThatAreNotObjects() throws {
        let database = try Database(root: nil)
        for (index, text) in notObjects.enumerated() {
            try database.save(server: [.insert(type: "Note", key: "\(index)", store: .default, json: Data(text.utf8), tag: tag)])
        }
        let rows = try database.execute(#"SELECT value, revert, hex(tag) FROM "values""#)
        #expect(rows.count == notObjects.count)
        #expect(rows.allSatisfy { $0 == [nil, nil, "010203"] })
    }

    @Test func aTagOnlyRowGivesWayToAnyLaterSave() throws {
        let database = try Database(root: nil)
        let bad: Database.Change = .insert(type: "Note", key: "1", store: .default, json: Data("oops".utf8), tag: tag)

        try database.save(server: [bad])
        try database.save([.remove(Note(id: "1", title: "A"))])
        #expect(try database.row("1").tag == "010203")

        try database.save([.insert(Note(id: "1", title: "A"))])
        var row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == "010203")

        let fresh = try Database(root: nil)
        try fresh.save(server: [bad, server(#"{"id":"1","title":"B"}"#, tag: Data([9]))])
        row = try fresh.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#) && row.revert == nil && row.tag == "09")

        try fresh.save(server: [bad, .remove(type: "Note", key: "1", store: .default)])
        #expect(try fresh.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func serverBodiesThatAreNotObjectsKeepLocalValuesAndTakeTheTag() throws {
        let database = try Database(root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save([.insert(Note(id: "1", title: "B"))])
        let before = try database.row("1")
        for text in notObjects {
            try database.save(server: [.insert(type: "Note", key: "1", store: .default, json: Data(text.utf8), tag: Data([9]))])
        }
        let after = try database.row("1")
        #expect(after.value == before.value && after.revert == before.revert)
        #expect(after.tag == "09")
    }

    @Test func savesServerValuesWithoutOrWithAnotherID() throws {
        let database = try Database(root: nil)
        try database.save(server: [
            .insert(type: "Note", key: "1", store: .default, json: Data(#"{"title":"A"}"#.utf8), tag: tag),
            .insert(type: "Note", key: "2", store: .default, json: Data(#"{"id":"3","title":"B"}"#.utf8), tag: tag),
            .insert(type: "Note", key: "4", store: .default, json: Data(#"{"id":{"n":4}}"#.utf8), tag: tag),
            .insert(type: "Note", key: "5", store: .default, json: Data("{}".utf8), tag: tag),
        ])
        #expect(try database.row("1").value == json(#"{"title":"A"}"#))
        #expect(try database.row("2").value == json(#"{"id":"3","title":"B"}"#))
        #expect(try database.row("4").value == json(#"{"id":{"n":4}}"#))
        #expect(try database.row("5").value == json("{}"))
        #expect(try database.execute(#"SELECT key FROM "values" WHERE key = '3'"#).isEmpty)
    }

    @Test func matchesNumberIDsToTheirKeyText() throws {
        let database = try Database(root: nil)
        try database.save(server: [.insert(type: "Note", key: "42", store: .default, json: Data(#"{"id":42}"#.utf8), tag: tag)])
        try database.save([.remove(Note.self, id: "42")])
        #expect(try database.row("42").value == nil)
    }

    @Test func serverValueWithoutTagClearsTheTag() throws {
        let database = try Database(root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save(server: [.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"B"}"#.utf8), tag: nil)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == nil)
    }

    @Test func savesOlderAndNewerShapesOfARegisteredType() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.save(server: [
            server(#"{"id":"1","title":"A"}"#, type: "Post", tag: tag),
            server(#"{"id":"2","title":"B","views":1,"color":"red"}"#, type: "Post", tag: tag),
            server(#"{"id":"3","title":7,"views":"many"}"#, type: "Post", tag: tag),
        ])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"A"}"#))
        #expect(try database.row("2").value == json(#"{"id":"2","title":"B","views":1,"color":"red"}"#))
        #expect(try database.row("3").value == json(#"{"id":"3","title":7,"views":"many"}"#))
    }

    @Test func aServerValueOfAnotherShapeReplacesLocalChanges() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":12}"#, type: "Post")
        // A newer version made `views` text: merging would upload our number over it.
        try database.save(server: [server(#"{"id":"1","title":"A","views":"many"}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A","views":"many"}"#))
        #expect(row.revert == nil)
        #expect(row.tag == "010203")
        #expect(try database.pending(in: .default).isEmpty)
    }

    @Test func aServerValueMissingADeclaredKeyReplacesLocalChanges() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":10}"#, type: "Post")
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#))
        #expect(row.revert == nil)
    }

    @Test func aServerValueOfAnotherShapeReplacesALocalDeletion() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: nil, type: "Post")
        try database.save(server: [server(#"{"id":"1","title":7,"views":10}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":7,"views":10}"#))
        #expect(row.revert == nil)
    }

    @Test func undeclaredKeysStillMergeWithLocalChanges() throws {
        let database = try Database(for: [Post.self], root: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":10}"#, type: "Post")
        try database.save(server: [server(#"{"id":"1","title":"A","views":10,"color":"red"}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":10,"color":"red"}"#))
        #expect(row.revert != nil)
    }

    @Test func anUnregisteredTypeAlwaysMerges() throws {
        let database = try Database(root: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":10}"#, type: "Post")
        try database.save(server: [server(#"{"id":"1","title":"A","views":"many"}"#, type: "Post", tag: tag)])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"B","views":"many"}"#))
    }

    @Test func mergesWithAValueCreatedLocallyThatNeverSynced() throws {
        let database = try Database(root: nil)
        try database.save([.insert(Note(id: "1", title: "Ours"))])
        try database.save(server: [server(#"{"id":"1","title":"Theirs"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"Ours"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"Theirs"}"#))
        #expect(row.tag == "010203")
    }

    @Test func appliesABatchInOrder() throws {
        let database = try Database(root: nil)
        try database.save(server: [
            server(#"{"id":"1","title":"A"}"#, tag: tag),
            server(#"{"id":"1","title":"B"}"#, tag: Data([9])),
            server(#"{"id":"2","title":"A"}"#, tag: tag),
            .remove(type: "Note", key: "2", store: .default),
        ])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#) && row.tag == "09")
        #expect(try database.execute(#"SELECT key FROM "values" WHERE key = '2'"#).isEmpty)
    }

    @Test func serverRemovalKeepsAValueTheServerNeverHad() throws {
        let database = try Database(root: nil)
        try database.save([.insert(Note(id: "1", title: "New"))])
        try database.save(server: [.remove(type: "Note", key: "1", store: .default)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"New"}"#))
        #expect(try synced(row) == .null)
    }

    @Test func serverRemovalOfAMissingValueDoesNothing() throws {
        let database = try Database(root: nil)
        try database.save(server: [.remove(type: "Note", key: "1", store: .default)])
        try database.save(server: [.remove(type: "Note", key: "1", store: "zone")])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    // MARK: Bad stored data

    @Test func serverWinsOverUnreadableLocalValues() throws {
        let database = try Database(root: nil)
        let revert = #"[{"remove":{"path":"/title"}}]"#
        for (key, value) in [("1", "oops"), ("2", "5"), ("3", "[1]"), ("4", #""text""#)] {
            try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', ?, ?, ?)"#, [key, value, revert])
            try database.save(server: [server(#"{"id":"\#(key)","title":"B"}"#, tag: tag)])
            let row = try database.row(key)
            #expect(row.value == json(#"{"id":"\#(key)","title":"B"}"#))
            #expect(row.revert == nil)
        }
    }

    @Test func serverWinsOverUnreadableLocalChanges() throws {
        let database = try Database(root: nil)
        for (key, revert) in [("1", "garbage"), ("2", "{}"), ("3", "[]"), ("4", #""x""#), ("5", "[1,2]")] {
            try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', ?, ?, ?)"#, [key, #"{"id":"\#(key)","title":"A"}"#, revert])
            try database.save(server: [server(#"{"id":"\#(key)","title":"B"}"#, tag: tag)])
            let row = try database.row(key)
            #expect(row.value == json(#"{"id":"\#(key)","title":"B"}"#))
            #expect(row.revert == nil)
        }
    }

    @Test func localDeletionWithUnreadableChangesStillStands() throws {
        let database = try Database(root: nil)
        try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', '1', NULL, 'garbage')"#)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"B"}"#))
    }

    @Test func appEditReplacesAnUnreadableStoredValueAsNew() throws {
        let database = try Database(root: nil)
        for (key, value) in [("1", "oops"), ("2", "5"), ("3", "[1]")] {
            try database.execute(#"INSERT INTO "values" (type, key, tag, value) VALUES ('Note', ?, X'01', ?)"#, [key, value])
            try database.save([.insert(Note(id: key, title: "B"))])
            let row = try database.row(key)
            #expect(row.value == json(#"{"id":"\#(key)","title":"B"}"#))
            #expect(try synced(row) == .null)
            #expect(row.tag == "01")
        }
    }

    @Test func appEditOverUnreadableChangesMeasuresFromTheStoredValue() throws {
        let database = try Database(root: nil)
        try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', '1', '{"id":"1","title":"A"}', 'garbage')"#)
        try database.save([.insert(Note(id: "1", title: "B"))])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
    }

    @Test func appRemovalOfAnUnreadableValueDeletesIt() throws {
        let database = try Database(root: nil)
        try database.execute(#"INSERT INTO "values" (type, key, tag, value) VALUES ('Note', '1', X'01', 'oops')"#)
        try database.save([.remove(Note(id: "1", title: "A"))])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func appRemovalOverUnreadableChangesLeavesADeletion() throws {
        let database = try Database(root: nil)
        try database.execute(#"INSERT INTO "values" (type, key, value, revert) VALUES ('Note', '1', '{"id":"1","title":"A"}', 'garbage')"#)
        try database.save([.remove(Note(id: "1", title: "A"))])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
    }

    @Test func appRemovalOfAMissingOrDeletedValueDoesNothing() throws {
        let database = try Database(root: nil)
        try database.save([.remove(Note(id: "1", title: "A"))])
        #expect(try database.execute(#"SELECT * FROM "values""#).isEmpty)

        try database.seed(synced: #"{"id":"2","title":"A"}"#, local: nil)
        let before = try database.row("2")
        try database.save([.remove(Note(id: "2", title: "A"))])
        let after = try database.row("2")
        #expect(after.value == nil && after.revert == before.revert)
    }

    // MARK: Bad app data and older apps

    @Test func ignoresAppChangesThatAreNotObjects() throws {
        let database = try Database(root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        for text in notObjects {
            try database.save([.insert(type: "Note", key: "1", store: .default, json: Data(text.utf8), tag: nil)])
        }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#) && row.revert == nil)
    }

    @Test func appSavesAreIdempotent() throws {
        let database = try Database(root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save([.insert(Note(id: "1", title: "B"))])
        let once = try database.row("1")
        try database.save([.insert(Note(id: "1", title: "B"))])
        let twice = try database.row("1")
        #expect(once.value == twice.value && once.tag == twice.tag)
        #expect(try synced(once) == synced(twice))
    }

    @Test func olderAppKeepsKeysItsTypeDoesNotDeclare() throws {
        let database = try Database(for: [Note.self], root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","color":"red"}"#, tag: tag)])
        try database.save([.insert(Note(id: "1", title: "B"))])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","color":"red"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"A","color":"red"}"#))
    }

    @Test func appSavesOverAValueItCannotReadAreIgnored() throws {
        let database = try Database(for: [Note.self], root: nil)
        try database.save(server: [server(#"{"id":"1","title":7,"color":"red"}"#, tag: tag)])
        try database.save([.insert(Note(id: "1", title: "B"))])
        try database.save([.insert(Note(id: "1", title: "C"))])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":7,"color":"red"}"#))
        #expect(row.revert == nil)
        #expect(try database.pending(in: .default).isEmpty)
    }

    @Test func appRemovalsOfAValueItCannotReadStillApply() throws {
        let database = try Database(for: [Note.self], root: nil)
        try database.save(server: [server(#"{"id":"1","title":7}"#, tag: tag)])
        try database.save([.remove(Note.self, id: "1")])
        #expect(try database.row("1").value == nil)
        #expect(try database.pending(in: .default).count == 1)
    }

    @Test func appSavesOverAnUnregisteredOrNeverSyncedValueStillApply() throws {
        let unregistered = try Database(root: nil)
        try unregistered.save(server: [server(#"{"id":"1","title":7}"#, tag: tag)])
        try unregistered.save([.insert(Note(id: "1", title: "B"))])
        #expect(try unregistered.row("1").value == json(#"{"id":"1","title":"B"}"#))
    }

    @Test func unregisteredAppTypesReplaceTheWholeValue() throws {
        let database = try Database(root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","color":"red"}"#, tag: tag)])
        try database.save([.insert(Note(id: "1", title: "B"))])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"B"}"#))
    }

    @Test func appCanClearAnOptionalItsTypeDeclares() throws {
        let database = try Database(for: [Draft.self], root: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","subtitle":"x"}"#, type: "Draft", tag: tag)])
        try database.save([.insert(Draft(id: "1", title: "A", subtitle: nil))])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"A"}"#))
    }
}

/// A server insertion whose key is the JSON's `"id"`.
private func server(_ text: String, type: String = "Note", tag: Data) -> Database.Change {
    let key = JSONRepresentation(text: text)?["id"]?.key ?? ""
    return .insert(type: type, key: key, store: .default, json: Data(text.utf8), tag: tag)
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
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
