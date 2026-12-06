import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftDatabase
@testable import SwiftDatabaseCouchDB
import Testing
import Versioning

private struct Note: Codable, Equatable, Identifiable {
    var id: String
    var title: String
}

private struct Page: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var body: String
}

/// A counter that merges by adding both sides' changes.
private struct Count: RawRepresentable, Codable, Equatable, Sendable, Mergeable {
    var rawValue: Int

    func merging(with theirs: Count, from base: Count) throws(MergeConflict) -> Count {
        try merging(with: theirs, from: base, using: .rawValue(.sum()))
    }
}

private struct Tally: Codable, Identifiable {
    var id: String
    var count: Count
}

private typealias Row = Database<CouchSyncServer>.Row

/// How every zone and document maps to CouchDB, with no server.
struct CouchMappingTests {
    @Test func everyZoneHasADatabaseNameThatMapsBack() {
        let names = ["a", "Work", "zone-A_1", "Trip ✓ 2026", "🎉", String(repeating: "é", count: 62)]
        for name in names {
            let databaseName = CouchSyncServer.databaseName(for: name)
            #expect(CouchSyncServer.zone(named: databaseName) == .some(name))
            #expect(databaseName.count <= 238)
            #expect(databaseName.allSatisfy { $0.isLowercase || $0.isNumber || "-_".contains($0) })
        }
        #expect(CouchSyncServer.databaseName(for: nil) == "swiftdb_default")
        #expect(CouchSyncServer.zone(named: "swiftdb_default") == .some(nil))
    }

    @Test func theLongestZoneNameFitsCouchDB() {
        #expect(CouchSyncServer.databaseName(for: String(repeating: "x", count: 124)).count == "swiftdb-".count + 199)
    }

    @Test func otherDatabasesAreNotZones() {
        for name in ["_users", "_replicator", "notes", "swiftdb", "swiftdb-", "swiftdb-0", "swiftdb-A", "swiftdb-ndfb"] {
            #expect(CouchSyncServer.zone(named: name) == nil, "\(name)")
        }
    }

    @Test func aDocumentIDIsTheTypeAndTheIDAsJSON() {
        #expect(CouchSyncServer.documentID(for: Row.ID(type: "Note", id: "a:b", zone: nil)) == #"Note:"a:b""#)
        #expect(CouchSyncServer.documentID(for: Row.ID(type: "Note", id: 7, zone: "work")) == "Note:7")
        let compound = Row.ID(type: "Note", id: ["b": 1, "a": 2], zone: nil)
        #expect(CouchSyncServer.documentID(for: compound) == #"Note:{"a":2,"b":1}"#)
    }

    @Test func aDocumentIsARowWithItsRevisionAsTag() throws {
        let result = try decode(#"{"id":"Note:\"a:b\"","doc":{"_id":"Note:\"a:b\"","_rev":"2-x","json":"{\"id\":\"a:b\"}"}}"#)
        let row = CouchSyncServer.row(from: result, in: nil)
        #expect(row == Row(id: Row.ID(type: "Note", id: "a:b", zone: nil), json: Data(#"{"id":"a:b"}"#.utf8), tag: Data("2-x".utf8)))
    }

    @Test func aDocumentTakesTheZoneOfItsDatabase() throws {
        let result = try decode(#"{"id":"Note:\"1\"","doc":{"_rev":"1-a","_id":"x","json":"{}"}}"#)
        #expect(CouchSyncServer.row(from: result, in: "work")?.id == Row.ID(type: "Note", id: "1", zone: "work"))
    }

    @Test func aDeletedDocumentIsARemoval() throws {
        let result = try decode(#"{"id":"Note:\"1\"","deleted":true,"doc":{"_id":"Note:\"1\"","_rev":"3-y","_deleted":true}}"#)
        #expect(CouchSyncServer.row(from: result, in: nil) == Row(id: Row.ID(type: "Note", id: "1", zone: nil), json: nil, tag: nil))
    }

    @Test func designAndForeignDocumentsBringNothing() throws {
        #expect(CouchSyncServer.row(from: try decode(#"{"id":"_design/views","doc":{"_id":"_design/views"}}"#), in: nil) == nil)
        #expect(CouchSyncServer.row(from: try decode(#"{"id":"plain","doc":{"_id":"plain"}}"#), in: nil) == nil)
        #expect(CouchSyncServer.row(from: try decode(#"{"id":"Note:not json","doc":{"_id":"Note:not json","json":"{}"}}"#), in: nil) == nil)
        #expect(CouchSyncServer.row(from: try decode(#"{"id":"Note:\"1\"","doc":{"_id":"Note:\"1\"","_rev":"1-a"}}"#), in: nil) == nil)
    }

    @Test func aNumericSequenceBecomesText() throws {
        let page = try JSONDecoder().decode(CouchSyncServer.ChangesPage.self, from: Data(#"{"results":[],"last_seq":42}"#.utf8))
        #expect(page.lastSeq.text == "42")
        #expect(page.pending == nil)
    }

    @Test func aRemovalDocumentCarriesOnlyItsIdRevisionAndDeletion() throws {
        let data = try JSONEncoder().encode(CouchSyncServer.Document(id: "Note:1", rev: "1-a", deleted: true))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["_id", "_rev", "_deleted"])
    }

    private func decode(_ text: String) throws -> CouchSyncServer.ChangesPage.Result {
        try JSONDecoder().decode(CouchSyncServer.ChangesPage.Result.self, from: Data(text.utf8))
    }
}

/// The CouchDB server CI starts, named by `COUCHDB_URL`, `COUCHDB_USER` and `COUCHDB_PASSWORD`.
private struct Couch {
    static let environment = ProcessInfo.processInfo.environment
    static var isAvailable: Bool { environment["COUCHDB_URL"] != nil }

    let url = URL(string: environment["COUCHDB_URL"] ?? "http://localhost:5984")!
    let username = environment["COUCHDB_USER"] ?? "admin"
    let password = environment["COUCHDB_PASSWORD"] ?? "password"

    var server: CouchSyncServer { CouchSyncServer(url: url, username: username, password: password) }

    /// Sends one request straight to CouchDB, as another program would.
    @discardableResult
    func send(_ method: String, _ path: String..., body: Data? = nil) async throws -> (data: Data, status: Int) {
        var target = url
        for component in path { target.append(path: component) }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Basic " + Data("\(username):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Waits for CouchDB to start, then deletes every database a test made.
    func reset() async throws {
        for attempt in 1...60 {
            if (try? await send("GET", "_up"))?.status == 200 { break }
            if attempt == 60 { throw URLError(.cannotConnectToHost) }
            try await Task.sleep(for: .seconds(1))
        }
        let (data, _) = try await send("GET", "_all_dbs")
        for name in try JSONDecoder().decode([String].self, from: data) where name.hasPrefix("swiftdb") {
            try await send("DELETE", name)
        }
    }

    /// Saves `json` as the text of the default zone's document for `key` of `type`, as another program would,
    /// over its current revision.
    func overwrite(_ type: String, key: String, json: String) async throws {
        let database = CouchSyncServer.databaseName(for: nil)
        let id = CouchSyncServer.documentID(for: Row.ID(type: type, id: key, zone: nil))
        let current = try JSONSerialization.jsonObject(with: try await send("GET", database, id).data) as? [String: Any]
        let document: [String: Any] = ["_id": id, "_rev": try #require(current?["_rev"] as? String), "json": json]
        let status = try await send("PUT", database, id, body: try JSONSerialization.data(withJSONObject: document)).status
        #expect(status == 201)
    }

    /// The JSON the server holds for `key` of `type` in the default zone.
    func json(_ type: String, key: String) async throws -> [String: Any]? {
        let id = CouchSyncServer.documentID(for: Row.ID(type: type, id: key, zone: nil))
        let document = try JSONSerialization.jsonObject(with: try await send("GET", CouchSyncServer.databaseName(for: nil), id).data) as? [String: Any]
        guard let text = document?["json"] as? String else { return nil }
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    /// A new device: an empty database in its own file, syncing with this server.
    func device() throws -> Database<CouchSyncServer> {
        try Database(for: [Note.self, Page.self, Tally.self], server: server, file: URL.temporaryDirectory.appending(components: UUID().uuidString, "Database.sqlite"))
    }
}

private extension Database {
    /// Each value's title by its id's text.
    func titles() throws -> [String: String] {
        var titles: [String: String] = [:]
        for row in try execute(#"SELECT id ->> '$.id', value FROM "values" WHERE value IS NOT NULL AND id ->> '$.type' = 'Note'"#) {
            guard let key = row[0] as? String, let text = row[1] as? String, let note = try? JSONDecoder().decode(Note.self, from: Data(text.utf8)) else { continue }
            titles[key] = note.title
        }
        return titles
    }

    /// The stored value whose id is `key`, decoded as `type`, or `nil` when it is missing or cannot be decoded.
    func value<T: Decodable>(_ type: T.Type, _ key: String) throws -> T? {
        try execute(#"SELECT value FROM "values" WHERE id ->> '$.id' = ? AND value IS NOT NULL"#, [key]).first?[0]
            .flatMap { ($0 as? String).flatMap { try? JSONDecoder().decode(type, from: Data($0.utf8)) } }
    }

    /// The stored JSON object whose id is `key`, whatever its shape.
    func object(_ key: String) throws -> [String: Any]? {
        guard let text = try execute(#"SELECT value FROM "values" WHERE id ->> '$.id' = ?"#, [key]).first?[0] as? String else { return nil }
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
}

/// Two devices syncing through a real CouchDB server, run one test at a time since they share it.
@Suite(.serialized, .enabled(if: Couch.isAvailable))
struct CouchSyncServerTests {
    private let couch = Couch()

    @Test func aValueReachesTheOtherDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Note(id: "1", title: "Hello")) }
        try await a.sync()
        try await b.sync()
        #expect(try b.titles() == ["1": "Hello"])
        #expect(try a.pending().isEmpty)
    }

    @Test func editsOnBothDevicesEndTheSameOnBoth() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(Note(id: "1", title: "From A")) }
        try await a.sync()
        // B edits against the older revision. Its sync fetches A's first, merges, then uploads.
        try b.transaction { $0.insert(Note(id: "1", title: "From B")) }
        try await b.sync()
        try await a.sync()
        #expect(try a.titles() == ["1": "From B"])
        #expect(try b.titles() == ["1": "From B"])
        #expect(try a.pending().isEmpty)
        #expect(try b.pending().isEmpty)
    }

    @Test func aRemovalReachesTheOtherDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert([Note(id: "1", title: "A"), Note(id: "2", title: "B")]) }
        try await a.sync()
        try await b.sync()
        try b.transaction { $0.delete(Note(id: "1", title: "A")) }
        try await b.sync()
        try await a.sync()
        #expect(try a.titles() == ["2": "B"])
        #expect(try b.pending().isEmpty)
    }

    @Test func anUploadAgainstAnOldRevisionIsLeftOut() async throws {
        try await couch.reset()
        let a = try couch.device()
        try a.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await a.sync()
        let stale = Row(id: Row.ID(type: "Note", id: "1", zone: nil), json: Data(#"{"id":"1","title":"Old"}"#.utf8), tag: Data("1-stale".utf8))
        let accepted = try await couch.server.upload([stale][...], to: CouchSyncServer.databaseName(for: nil))
        #expect(accepted.isEmpty)
    }

    @Test func aZoneIsCreatedAndFoundByTheOtherDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        let packing = Note(id: "1", title: "Packing")
        try a.transaction { $0.insert(packing, in: "Trip ✓ 2026") }
        try await a.sync()
        let (data, _) = try await couch.send("GET", "_all_dbs")
        #expect(try JSONDecoder().decode([String].self, from: data).contains(CouchSyncServer.databaseName(for: "Trip ✓ 2026")))
        try await b.sync()
        #expect(try b.fetch(Note.self, id: "1", in: "Trip ✓ 2026") == packing)
        #expect(try b.fetch(Note.self, id: "1") == nil)
    }

    @Test func aZoneRemovedOnTheServerIsRemovedOnEveryDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        let packing = Note(id: "1", title: "Packing")
        let home = Note(id: "1", title: "Home")
        try a.transaction { $0.insert(packing, in: "Trip") }
        try a.transaction { $0.insert(home) }
        try await a.sync()
        try await b.sync()
        #expect(try b.fetch(Note.self, id: "1", in: "Trip") == packing)
        try await couch.server.remove(zone: "Trip")
        try await a.sync()
        try await b.sync()
        #expect(try a.fetch(Note.self, id: "1", in: "Trip") == nil)
        #expect(try b.fetch(Note.self, id: "1", in: "Trip") == nil)
        #expect(try b.fetch(Note.self, id: "1") == home)
    }

    @Test func aNewZoneIsNeverMistakenForARemovedOne() async throws {
        try await couch.reset()
        let a = try couch.device()
        try await a.sync()
        // Saved before its database exists: it is sent, not removed.
        let packing = Note(id: "1", title: "Packing")
        try a.transaction { $0.insert(packing, in: "Trip") }
        try await a.sync()
        try await a.sync()
        #expect(try a.fetch(Note.self, id: "1", in: "Trip") == packing)
        #expect(try a.pending().isEmpty)
    }

    @Test func manyValuesArriveInPages() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert((1...1201).map { Note(id: String($0), title: "Note \($0)") }) }
        try await a.sync()
        #expect(try a.pending().isEmpty)
        try await b.sync()
        #expect(try b.titles().count == 1201)
        #expect(try !b.tokens().isEmpty)
    }

    @Test func aSecondSyncFetchesOnlyWhatChanged() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Note(id: "1", title: "A")) }
        try await a.sync()
        try await b.sync()
        let first = try b.tokens()
        #expect(!first.isEmpty)
        try await b.sync()
        #expect(try b.tokens() == first)
        try a.transaction { $0.insert(Note(id: "2", title: "B")) }
        try await a.sync()
        try await b.sync()
        #expect(try b.tokens() != first)
        #expect(try b.titles() == ["1": "A", "2": "B"])
    }

    // MARK: Merging

    @Test func editsToDifferentPropertiesCombineOnBothDevices() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Page(id: "1", title: "Title", body: "Body")) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(Page(id: "1", title: "A's title", body: "Body")) }
        try await a.sync()
        // B edits the body against the older revision. Its fetch merges A's title in, three ways from the base.
        try b.transaction { $0.insert(Page(id: "1", title: "Title", body: "B's body")) }
        try await b.sync()
        try await a.sync()
        let merged = Page(id: "1", title: "A's title", body: "B's body")
        #expect(try a.value(Page.self, "1") == merged)
        #expect(try b.value(Page.self, "1") == merged)
        #expect(try a.pending().isEmpty)
        #expect(try b.pending().isEmpty)
    }

    @Test func theSameValueCreatedOnBothDevicesConvergesWithNoBase() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        // Neither device has synced, so B's merge has no base: a two-way merge.
        try a.transaction { $0.insert(Page(id: "1", title: "Shared", body: "From A")) }
        try b.transaction { $0.insert(Page(id: "1", title: "Shared", body: "From B")) }
        try await a.sync()
        try await b.sync()
        try await a.sync()
        // What both agree on stays, and the conflicting body keeps the merge strategy's side, B's own.
        let merged = Page(id: "1", title: "Shared", body: "From B")
        #expect(try a.value(Page.self, "1") == merged)
        #expect(try b.value(Page.self, "1") == merged)
        #expect(try b.pending().isEmpty)
    }

    @Test func aMergeableCountAddsBothDevicesIncrements() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Tally(id: "1", count: Count(rawValue: 10))) }
        try await a.sync()
        try await b.sync()
        try a.transaction { $0.insert(Tally(id: "1", count: Count(rawValue: 11))) }
        try await a.sync()
        try b.transaction { $0.insert(Tally(id: "1", count: Count(rawValue: 12))) }
        try await b.sync()
        try await a.sync()
        #expect(try a.value(Tally.self, "1")?.count.rawValue == 13)
        #expect(try b.value(Tally.self, "1")?.count.rawValue == 13)
        #expect(try await couch.json("Tally", key: "1")?["count"] as? Int == 13)
    }

    // MARK: Bad data

    @Test func malformedJSONIsNeverMergedAndTheNextUploadRepairsIt() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Page(id: "1", title: "Title", body: "Body")) }
        try await a.sync()
        try await b.sync()
        try await couch.overwrite("Page", key: "1", json: "{broken")
        // A has no edits: the broken body is ignored and its value stays.
        try await a.sync()
        #expect(try a.value(Page.self, "1") == Page(id: "1", title: "Title", body: "Body"))
        // B has an edit: the broken body is ignored, but its revision is kept, so B's upload is accepted.
        try b.transaction { $0.insert(Page(id: "1", title: "Title", body: "Fixed")) }
        try await b.sync()
        #expect(try b.pending().isEmpty)
        #expect(try await couch.json("Page", key: "1")?["body"] as? String == "Fixed")
        try await a.sync()
        #expect(try a.value(Page.self, "1") == Page(id: "1", title: "Title", body: "Fixed"))
    }

    @Test func anOlderAppNeverSavesOverAValueItCannotRead() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Page(id: "1", title: "Title", body: "Body")) }
        try await a.sync()
        try await b.sync()
        // A newer version, say, changed `title` to a number and added a key this app does not know.
        try await couch.overwrite("Page", key: "1", json: #"{"id":"1","title":42,"body":"Body","pinned":true}"#)
        try await a.sync()
        // Saved as the server sent it, so `Page` cannot read it and the app sees it as missing.
        #expect(try a.value(Page.self, "1") == nil)
        #expect(try a.object("1")?["title"] as? NSNumber == 42)
        // A blind save from this app keeps the title it cannot read, and changes nothing else, so nothing goes up.
        try a.transaction { $0.insert(Page(id: "1", title: "Title again", body: "Body")) }
        #expect(try a.pending().isEmpty)
        try await a.sync()
        let server = try #require(try await couch.json("Page", key: "1"))
        #expect(server["title"] as? NSNumber == 42)
        #expect(server["pinned"] as? NSNumber == 1)
        try await b.sync()
        #expect(try b.object("1")?["title"] as? NSNumber == 42)
    }

    @Test func anIncompatibleValueMergesWithALocalEditThreeWays() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Page(id: "1", title: "Title", body: "Body")) }
        try await a.sync()
        try await b.sync()
        try await couch.overwrite("Page", key: "1", json: #"{"id":"1","title":"Title","body":"Body","pinned":true}"#)
        // B's edit to the body meets the server's added key: both survive the merge.
        try b.transaction { $0.insert(Page(id: "1", title: "Title", body: "B's body")) }
        try await b.sync()
        let server = try #require(try await couch.json("Page", key: "1"))
        #expect(server["body"] as? String == "B's body")
        #expect(server["pinned"] as? NSNumber == 1)
        #expect(try b.pending().isEmpty)
    }

    @Test func anOlderDeviceNeverUploadsItsShapeOverANewerOne() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.transaction { $0.insert(Page(id: "1", title: "Title", body: "Body")) }
        try await a.sync()
        try await b.sync()
        // B, an older version, edits the title while a newer version makes it a number.
        try b.transaction { $0.insert(Page(id: "1", title: "B's title", body: "Body")) }
        try await couch.overwrite("Page", key: "1", json: #"{"id":"1","title":42,"body":"Body"}"#)
        try await b.sync()
        #expect(try b.pending().isEmpty)
        #expect(try b.object("1")?["title"] as? NSNumber == 42)
        #expect(try await couch.json("Page", key: "1")?["title"] as? NSNumber == 42)
    }
}
