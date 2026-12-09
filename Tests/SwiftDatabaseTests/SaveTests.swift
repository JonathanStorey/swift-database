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

private struct Draft: Codable, Identifiable {
    var id: String
    var title: String
    var subtitle: String?
}

/// Every server body that is not a JSON object.
private let notObjects = ["", "not json", "{", "null", "[]", #"[{"id":"1"}]"#, #""text""#, "5", "true"]

struct SaveTests {
    let tag = "010203"

    // MARK: Server

    @Test func insertsServerValue() throws {
        let database = try TaggedDatabase(for: [Post.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A","views":0}"#))
        #expect(row.patch == nil)
        #expect(row.tag == "010203")
    }

    @Test func savesAnEmptyTag() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.save(server: [serverRow("42", type: "Other", json: Data(#"{"id":42}"#.utf8), tag: "")])
        #expect(try database.text(#"SELECT id, CAST(tag AS TEXT) FROM "values""#) == [[#"{"id":"42","type":"Other","zone":"Default"}"#, #""""#]])
    }

    @Test func replacesValueInSync() throws {
        let database = try TaggedDatabase(for: [Post.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","views":0}"#, type: "Post", tag: tag)])
        try database.save(server: [server(#"{"id":"1","title":"B","views":0}"#, type: "Post", tag: "09")])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":0}"#))
        #expect(row.tag == "09")
    }

    @Test func keepsChangesFromBothSides() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A","body":"x"}"#, local: #"{"id":"1","title":"B","body":"x"}"#)
        try database.save(server: [server(#"{"id":"1","title":"A","body":"y"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","body":"y"}"#))
        // The local title is still unsynced, now measured against the server's latest value.
        #expect(try synced(row) == json(#"{"id":"1","title":"A","body":"y"}"#))
    }

    @Test func conflictsKeepTheLocalChangeWithoutBothDates() throws {
        let earlier = Date(timeIntervalSince1970: 1_000), later = Date(timeIntervalSince1970: 2_000)
        for (oursModified, theirsModified) in [(nil, nil), (earlier, nil), (nil, later), (later, later)] as [(Date?, Date?)] {
            let database = try TaggedDatabase(for: [], file: nil)
            try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"Ours"}"#, modified: oursModified)
            try database.save(server: [server(#"{"id":"1","title":"Theirs"}"#, tag: tag, modified: theirsModified)])
            #expect(try database.row("1").value == json(#"{"id":"1","title":"Ours"}"#))
        }
    }

    @Test func conflictsKeepTheSideModifiedLater() throws {
        let earlier = Date(timeIntervalSince1970: 1_000), later = Date(timeIntervalSince1970: 2_000)
        // The server's change is later: it wins the title, and the local body, which no one fought over, stays pending
        // with the later date, so a third device's change made in between loses to it too.
        let database = try TaggedDatabase(for: [], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A","body":"x"}"#, local: #"{"id":"1","title":"Ours","body":"y"}"#, modified: earlier)
        try database.save(server: [server(#"{"id":"1","title":"Theirs","body":"x"}"#, tag: tag, modified: later)])
        var row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"Theirs","body":"y"}"#))
        #expect(try database.modified("1") == later)
        #expect(row.patch != nil)

        // The local change is later: it wins.
        try database.seed(synced: #"{"id":"2","title":"A"}"#, local: #"{"id":"2","title":"Ours"}"#, modified: later)
        try database.save(server: [server(#"{"id":"2","title":"Theirs"}"#, tag: tag, modified: earlier)])
        row = try database.row("2")
        #expect(row.value == json(#"{"id":"2","title":"Ours"}"#))

        // Every conflict went to the server's side, so nothing is left to send, and the row takes its date.
        try database.seed(synced: #"{"id":"3","title":"A"}"#, local: #"{"id":"3","title":"Ours"}"#, modified: earlier)
        try database.save(server: [server(#"{"id":"3","title":"Theirs"}"#, tag: tag, modified: later)])
        row = try database.row("3")
        #expect(row.patch == nil)
        #expect(try database.modified("3") == later)
    }

    @Test func appSavesRecordWhenTheValueWasModified() throws {
        let database = try TaggedDatabase(for: [Draft.self], file: nil)
        let before = Date.now
        try database.transaction { batch in batch.insert(Draft(id: "1", title: "A")) }
        let modified = try #require(try database.pending().first?.modified)
        #expect(modified >= before.addingTimeInterval(-0.001) && modified <= .now.addingTimeInterval(0.001))

        // Our own upload coming back without a date keeps ours.
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, type: "Draft", tag: tag)])
        #expect(try database.modified("1") == modified)
    }

    @Test func registeredTypesMergeByTheirMergeableRules() throws {
        let synced = #"{"id":"1","title":"A","views":10}"#
        let local = #"{"id":"1","title":"A","views":12}"#
        let theirs = #"{"id":"1","title":"A","views":15,"extra":true}"#

        let registered = try TaggedDatabase(for: [Post.self], file: nil)
        try registered.seed(synced: synced, local: local, type: "Post")
        try registered.save(server: [server(theirs, type: "Post", tag: tag)])
        // Views sums both sides' changes, and the key `Post` does not know survives.
        #expect(try registered.row("1").value == json(#"{"id":"1","title":"A","views":17,"extra":true}"#))

        let unregistered = try TaggedDatabase(for: [], file: nil)
        try unregistered.seed(synced: synced, local: local, type: "Post")
        try unregistered.save(server: [server(theirs, type: "Post", tag: tag)])
        #expect(try unregistered.row("1").value == json(#"{"id":"1","title":"A","views":12,"extra":true}"#))
    }

    @Test func aServerValueEqualToOursEndsOurChangesWithoutMerging() throws {
        let database = try TaggedDatabase(for: [Post.self], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":12}"#, type: "Post")
        // Our upload coming back: a sum would count our +2 again and make 14.
        try database.save(server: [server(#"{"views":12,"title":"B","id":"1"}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":12}"#))
        #expect(row.patch == nil)
        #expect(row.tag == "010203")
    }

    @Test func localDeletionStands() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: nil)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == "010203")
    }

    @Test func unreadableLocalChangesKeepTheServer() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.execute(#"INSERT INTO "values" (id, value, patch) VALUES ('{"id":"1","type":"Note","zone":"Default"}', '{"id":"1"}', 'garbage')"#)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.patch == nil)
    }

    @Test func storesValuesTheTypeCannotRead() throws {
        let database = try TaggedDatabase(for: [V1.Item.self], file: nil)
        try database.save(server: [server(#"{"id":"1","name":5}"#, type: "Item", tag: tag)])
        #expect(try database.row("1").value == json(#"{"id":"1","name":5}"#))
    }

    @Test func serverRemovalWinsOverLocalChanges() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A"}"#, local: #"{"id":"1","title":"B"}"#)
        try database.save(server: [removal("1", type: "Note")])
        #expect(try database.text(#"SELECT * FROM "values""#).isEmpty)
    }

    // MARK: App

    @Test func appInsertIsPendingFromNothing() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == nil)
    }

    @Test func appEditKeepsTagAndMeasuresFromSynced() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        var row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
        #expect(row.tag == "010203")

        // Editing back to the synced value leaves nothing pending.
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        row = try database.row("1")
        #expect(row.patch == nil)
    }

    @Test func appRemovalOfUnsyncedValueDeletesIt() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try database.transaction { $0.delete(Note(id: "1", title: "A")) }
        #expect(try database.text(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func appRemovalOfSyncedValueLeavesDeletion() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.transaction { $0.delete(Note(id: "1", title: "stale")) }
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
        #expect(row.tag == "010203")
    }

    // MARK: Removing all

    @Test func removingAllButValuesMakesEveryValuePendingAsNew() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [
            server(#"{"id":"1","title":"A"}"#, tag: tag),
            server(#"{"id":"2","title":"A"}"#, tag: tag),
            serverRow("4", type: "Note", json: Data("oops".utf8), tag: tag),
        ])
        try database.transaction { batch in
            batch.insert(Note(id: "1", title: "B"))
            batch.delete(Note(id: "2", title: "A"))
        }
        try database.execute(#"INSERT INTO "values" (id, tag, value) VALUES ('{"id":"3","type":"Note","zone":"Default"}', X'01', 'oops')"#)

        try TaggedDatabase.Session(database: database).transaction { $0.rebaseAll() }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == nil)
        #expect(try database.text(#"SELECT id ->> '$.id' FROM "values""#) == [["1"]])
    }

    // MARK: Bad server data

    @Test func keepsOnlyTheTagOfServerBodiesThatAreNotObjects() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        for (index, text) in notObjects.enumerated() {
            try database.save(server: [serverRow("\(index)", type: "Note", json: Data(text.utf8), tag: tag)])
        }
        let rows = try database.text(#"SELECT value, patch, CAST(tag AS TEXT) ->> '$' FROM "values""#)
        #expect(rows.count == notObjects.count)
        #expect(rows.allSatisfy { $0 == [nil, nil, "010203"] })
    }

    @Test func aTagOnlyRowGivesWayToAnyLaterSave() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        let bad: Database<Tagged>.Snapshot = serverRow("1", type: "Note", json: Data("oops".utf8), tag: tag)

        try database.save(server: [bad])
        try database.transaction { $0.delete(Note(id: "1", title: "A")) }
        #expect(try database.row("1").tag == "010203")

        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        var row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#))
        #expect(try synced(row) == .null)
        #expect(row.tag == "010203")

        let fresh = try TaggedDatabase(for: [Note.self], file: nil)
        try fresh.save(server: [bad, server(#"{"id":"1","title":"B"}"#, tag: "09")])
        row = try fresh.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#) && row.patch == nil && row.tag == "09")

        try fresh.save(server: [bad, removal("1", type: "Note")])
        #expect(try fresh.text(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func serverBodiesThatAreNotObjectsKeepLocalValuesAndTakeTheTag() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        let before = try database.row("1")
        for text in notObjects {
            try database.save(server: [serverRow("1", type: "Note", json: Data(text.utf8), tag: "09")])
        }
        let after = try database.row("1")
        #expect(after.value == before.value && after.patch == before.patch)
        #expect(after.tag == "09")
    }

    @Test func savesServerValuesWithoutOrWithAnotherID() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.save(server: [
            serverRow("1", type: "Note", json: Data(#"{"title":"A"}"#.utf8), tag: tag),
            serverRow("2", type: "Note", json: Data(#"{"id":"3","title":"B"}"#.utf8), tag: tag),
            serverRow("4", type: "Note", json: Data(#"{"id":{"n":4}}"#.utf8), tag: tag),
            serverRow("5", type: "Note", json: Data("{}".utf8), tag: tag),
        ])
        #expect(try database.row("1").value == json(#"{"title":"A"}"#))
        #expect(try database.row("2").value == json(#"{"id":"3","title":"B"}"#))
        #expect(try database.row("4").value == json(#"{"id":{"n":4}}"#))
        #expect(try database.row("5").value == json("{}"))
        #expect(try database.text(#"SELECT id ->> '$.id' FROM "values" WHERE id ->> '$.id' = '3'"#).isEmpty)
    }

    @Test func removesAServerValueByItsID() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [serverRow("42", type: "Note", json: Data(#"{"id":"42"}"#.utf8), tag: tag)])
        try database.transaction { $0.delete(Note.self, id: "42") }
        #expect(try database.row("42").value == nil)
    }

    @Test func serverValueWithoutTagClearsTheTag() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.save(server: [serverRow("1", type: "Note", json: Data(#"{"id":"1","title":"B"}"#.utf8), tag: nil)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(row.tag == nil)
    }

    @Test func savesOlderAndNewerShapesOfARegisteredType() throws {
        let database = try TaggedDatabase(for: [Post.self], file: nil)
        try database.save(server: [
            server(#"{"id":"1","title":"A"}"#, type: "Post", tag: tag),
            server(#"{"id":"2","title":"B","views":1,"color":"red"}"#, type: "Post", tag: tag),
            server(#"{"id":"3","title":7,"views":"many"}"#, type: "Post", tag: tag),
        ])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"A"}"#))
        #expect(try database.row("2").value == json(#"{"id":"2","title":"B","views":1,"color":"red"}"#))
        #expect(try database.row("3").value == json(#"{"id":"3","title":7,"views":"many"}"#))
    }

    @Test func aServerKeyOfAnotherShapeStaysAndTheRestMerges() throws {
        let database = try TaggedDatabase(for: [Post.self], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":12}"#, type: "Post")
        // A newer version made `views` text: merging it would upload our number over it, but the title still merges.
        try database.save(server: [server(#"{"id":"1","title":"A","views":"many"}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":"many"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"A","views":"many"}"#))
        #expect(row.tag == "010203")
        #expect(try database.pending().count == 1)
    }

    @Test func aLocalDeletionStandsAgainstAServerValueOfAnotherShape() throws {
        let database = try TaggedDatabase(for: [Post.self], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: nil, type: "Post")
        try database.save(server: [server(#"{"id":"1","title":7,"views":10}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":7,"views":10}"#))
    }

    @Test func undeclaredKeysStillMergeWithLocalChanges() throws {
        let database = try TaggedDatabase(for: [Post.self], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":10}"#, type: "Post")
        try database.save(server: [server(#"{"id":"1","title":"A","views":10,"color":"red"}"#, type: "Post", tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","views":10,"color":"red"}"#))
        #expect(row.patch != nil)
    }

    @Test func anUnregisteredTypeAlwaysMerges() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.seed(synced: #"{"id":"1","title":"A","views":10}"#, local: #"{"id":"1","title":"B","views":10}"#, type: "Post")
        try database.save(server: [server(#"{"id":"1","title":"A","views":"many"}"#, type: "Post", tag: tag)])
        #expect(try database.row("1").value == json(#"{"id":"1","title":"B","views":"many"}"#))
    }

    @Test func mergesWithAValueCreatedLocallyThatNeverSynced() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "Ours")) }
        try database.save(server: [server(#"{"id":"1","title":"Theirs"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"Ours"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"Theirs"}"#))
        #expect(row.tag == "010203")
    }

    @Test func appliesABatchInOrder() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.save(server: [
            server(#"{"id":"1","title":"A"}"#, tag: tag),
            server(#"{"id":"1","title":"B"}"#, tag: "09"),
            server(#"{"id":"2","title":"A"}"#, tag: tag),
            removal("2", type: "Note"),
        ])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#) && row.tag == "09")
        #expect(try database.text(#"SELECT id ->> '$.id' FROM "values" WHERE id ->> '$.id' = '2'"#).isEmpty)
    }

    @Test func serverRemovalKeepsAValueTheServerNeverHad() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "New")) }
        try database.save(server: [removal("1", type: "Note")])
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"New"}"#))
        #expect(try synced(row) == .null)
    }

    @Test func serverRemovalOfAMissingValueDoesNothing() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.save(server: [removal("1", type: "Note")])
        try database.save(server: [removal("1", type: "Note")])
        #expect(try database.text(#"SELECT * FROM "values""#).isEmpty)
    }

    // MARK: Bad stored data

    @Test func serverWinsOverUnreadableLocalValues() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        let patch = #"[{"remove":{"path":"/title"}}]"#
        for (key, value) in [("1", "oops"), ("2", "5"), ("3", "[1]"), ("4", #""text""#)] {
            try database.execute(#"INSERT INTO "values" (id, value, patch) VALUES (json_object('id', ?, 'type', 'Note', 'zone', 'Default'), ?, ?)"#, [key, value, patch])
            try database.save(server: [server(#"{"id":"\#(key)","title":"B"}"#, tag: tag)])
            let row = try database.row(key)
            #expect(row.value == json(#"{"id":"\#(key)","title":"B"}"#))
            #expect(row.patch == nil)
        }
    }

    @Test func serverWinsOverUnreadableLocalChanges() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        for (key, patch) in [("1", "garbage"), ("2", "{}"), ("3", "[]"), ("4", #""x""#), ("5", "[1,2]")] {
            try database.execute(#"INSERT INTO "values" (id, value, patch) VALUES (json_object('id', ?, 'type', 'Note', 'zone', 'Default'), ?, ?)"#, [key, #"{"id":"\#(key)","title":"A"}"#, patch])
            try database.save(server: [server(#"{"id":"\#(key)","title":"B"}"#, tag: tag)])
            let row = try database.row(key)
            #expect(row.value == json(#"{"id":"\#(key)","title":"B"}"#))
            #expect(row.patch == nil)
        }
    }

    @Test func localDeletionWithUnreadableChangesStillStands() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.execute(#"INSERT INTO "values" (id, value, patch) VALUES ('{"id":"1","type":"Note","zone":"Default"}', NULL, 'garbage')"#)
        try database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: tag)])
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"B"}"#))
    }

    @Test func appEditReplacesAnUnreadableStoredValueAsNew() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        for (key, value) in [("1", "oops"), ("2", "5"), ("3", "[1]")] {
            try database.execute(#"INSERT INTO "values" (id, tag, value) VALUES (json_object('id', ?, 'type', 'Note', 'zone', 'Default'), CAST('"01"' AS BLOB), ?)"#, [key, value])
            try database.transaction { $0.insert(Note(id: key, title: "B")) }
            let row = try database.row(key)
            #expect(row.value == json(#"{"id":"\#(key)","title":"B"}"#))
            #expect(try synced(row) == .null)
            #expect(row.tag == "01")
        }
    }

    @Test func appEditOverUnreadableChangesMeasuresFromTheStoredValue() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.execute(#"INSERT INTO "values" (id, value, patch) VALUES ('{"id":"1","type":"Note","zone":"Default"}', '{"id":"1","title":"A"}', 'garbage')"#)
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
    }

    @Test func appRemovalOfAnUnreadableValueDeletesIt() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.execute(#"INSERT INTO "values" (id, tag, value) VALUES ('{"id":"1","type":"Note","zone":"Default"}', X'01', 'oops')"#)
        try database.transaction { $0.delete(Note(id: "1", title: "A")) }
        #expect(try database.text(#"SELECT * FROM "values""#).isEmpty)
    }

    @Test func appRemovalOverUnreadableChangesLeavesADeletion() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.execute(#"INSERT INTO "values" (id, value, patch) VALUES ('{"id":"1","type":"Note","zone":"Default"}', '{"id":"1","title":"A"}', 'garbage')"#)
        try database.transaction { $0.delete(Note(id: "1", title: "A")) }
        let row = try database.row("1")
        #expect(row.value == nil)
        #expect(try synced(row) == json(#"{"id":"1","title":"A"}"#))
    }

    @Test func appRemovalOfAMissingOrDeletedValueDoesNothing() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.delete(Note(id: "1", title: "A")) }
        #expect(try database.text(#"SELECT * FROM "values""#).isEmpty)

        try database.seed(synced: #"{"id":"2","title":"A"}"#, local: nil)
        let before = try database.row("2")
        try database.transaction { $0.delete(Note(id: "2", title: "A")) }
        let after = try database.row("2")
        #expect(after.value == nil && after.patch == before.patch)
    }

    // MARK: Bad app data and older apps

    @Test func appChangesThatAreNotObjectsThrowAndChangeNothing() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        for text in notObjects {
            let error = #expect(throws: DatabaseError.self, "\(text)") {
                try database.apply([.row(serverRow("1", type: "Note", json: Data(text.utf8), tag: nil))])
            }
            #expect(error?.schemaMessage == "Note does not encode as a JSON object, so no value of it can be stored.")
        }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"A"}"#) && row.patch == nil)
    }

    @Test func appSavesAreIdempotent() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: tag)])
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        let once = try database.row("1")
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        let twice = try database.row("1")
        #expect(once.value == twice.value && once.tag == twice.tag)
        #expect(try synced(once) == synced(twice))
    }

    @Test func olderAppKeepsKeysItsTypeDoesNotDeclare() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","color":"red"}"#, tag: tag)])
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":"B","color":"red"}"#))
        #expect(try synced(row) == json(#"{"id":"1","title":"A","color":"red"}"#))
    }

    @Test func appSavesKeepTheKeysTheAppCannotRead() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":7,"color":"red"}"#, tag: tag)])
        try database.transaction { $0.insert(Note(id: "1", title: "B")) }
        try database.transaction { $0.insert(Note(id: "1", title: "C")) }
        let row = try database.row("1")
        #expect(row.value == json(#"{"id":"1","title":7,"color":"red"}"#))
        #expect(row.patch == nil, "The only key the app changed is one it cannot read.")
        #expect(try database.pending().isEmpty)
    }

    @Test func appRemovalsOfAValueItCannotReadStillApply() throws {
        let database = try TaggedDatabase(for: [Note.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":7}"#, tag: tag)])
        try database.transaction { $0.delete(Note.self, id: "1") }
        #expect(try database.row("1").value == nil)
        #expect(try database.pending().count == 1)
    }

    @Test func appInsertsOfAnUnregisteredTypeThrowAndChangeNothing() throws {
        let database = try TaggedDatabase(for: [], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","color":"red"}"#, tag: tag)])
        let error = #expect(throws: DatabaseError.self) {
            try database.transaction { batch in
                batch.insert(Note(id: "2", title: "C"))
                batch.insert(Note(id: "1", title: "B"))
            }
        }
        #expect(error?.schemaMessage == "Note is not registered, so no value of it can be stored. Add it to Database(for:).")
        #expect(try database.row("1").value == json(#"{"id":"1","title":"A","color":"red"}"#))
        #expect(try database.ids().count == 1, "The whole transaction rolls back.")
        // Deleting one by id is harmless, so it still applies.
        try database.transaction { $0.delete(Note.self, id: "1") }
        #expect(try database.row("1").value == nil)
    }

    @Test func appCanClearAnOptionalItsTypeDeclares() throws {
        let database = try TaggedDatabase(for: [Draft.self], file: nil)
        try database.save(server: [server(#"{"id":"1","title":"A","subtitle":"x"}"#, type: "Draft", tag: tag)])
        try database.transaction { $0.insert(Draft(id: "1", title: "A", subtitle: nil)) }
        #expect(try database.row("1").value == json(#"{"id":"1","title":"A"}"#))
    }
}

private func json(_ text: String) -> JSONRepresentation? {
    JSONRepresentation(text: text)
}

/// The value at the last sync for a stored `row`: its value with its patch applied, `null` for nothing.
private func synced(_ row: (value: JSONRepresentation?, patch: String?, tag: String?)) throws -> JSONRepresentation? {
    let value = row.value ?? .null
    guard let patch = row.patch else { return value }
    return value.applying(try JSONDecoder().decode(JSONDifference.self, from: Data(patch.utf8)))
}
