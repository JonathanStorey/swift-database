import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftDatabase
@testable import SwiftDatabaseCouchDB
import Synchronization
import Testing
import Versioning

private struct Note: Codable, Identifiable {
    var id: String
    var title: String
}

/// How every store and document maps to CouchDB, with no server.
struct CouchMappingTests {
    @Test func everyStoreHasADatabaseNameThatMapsBack() {
        let names = ["a", "Work", "zone-A_1", "Trip ✓ 2026", "🎉", String(repeating: "é", count: 62)]
        for name in names {
            let storage = Database.Storage.named(name)
            let databaseName = CouchSyncServer.databaseName(for: storage)
            #expect(CouchSyncServer.storage(named: databaseName ?? "") == storage)
            #expect(databaseName?.count ?? .max <= 238)
            #expect(databaseName?.allSatisfy { $0.isLowercase || $0.isNumber || "-_".contains($0) } == true)
        }
        #expect(CouchSyncServer.databaseName(for: .default) == "swiftdb_default")
        #expect(CouchSyncServer.storage(named: "swiftdb_default") == .default)
        #expect(CouchSyncServer.databaseName(for: .inMemory) == nil)
    }

    @Test func theLongestStoreNameFitsCouchDB() throws {
        let name = try #require(CouchSyncServer.databaseName(for: .named(String(repeating: "x", count: 124))))
        #expect(name.count == "swiftdb-".count + 199)
    }

    @Test func otherDatabasesAreNotStores() {
        for name in ["_users", "_replicator", "notes", "swiftdb", "swiftdb-", "swiftdb-0", "swiftdb-A", "swiftdb-ndfb"] {
            #expect(CouchSyncServer.storage(named: name) == nil, "\(name)")
        }
    }

    @Test func aDocumentIsAnInsertionWithItsRevisionAsTag() throws {
        let result = try decode(#"{"id":"Note:a:b","doc":{"_id":"Note:a:b","_rev":"2-x","type":"Note","key":"a:b","json":"{\"id\":\"a:b\"}"}}"#)
        let change = CouchSyncServer.change(from: result, in: "zone")
        #expect(change == .insert(type: "Note", key: "a:b", store: "zone", json: Data(#"{"id":"a:b"}"#.utf8), tag: Data("2-x".utf8)))
    }

    @Test func aDeletedDocumentIsARemoval() throws {
        let result = try decode(#"{"id":"Note:1","deleted":true,"doc":{"_id":"Note:1","_rev":"3-y","_deleted":true}}"#)
        #expect(CouchSyncServer.change(from: result, in: .default) == .remove(type: "Note", key: "1", store: .default))
    }

    @Test func designAndForeignDocumentsBringNothing() throws {
        #expect(CouchSyncServer.change(from: try decode(#"{"id":"_design/views","doc":{"_id":"_design/views"}}"#), in: .default) == nil)
        #expect(CouchSyncServer.change(from: try decode(#"{"id":"plain","doc":{"_id":"plain"}}"#), in: .default) == nil)
        #expect(CouchSyncServer.change(from: try decode(#"{"id":"Note:1","doc":{"_id":"Note:1","_rev":"1-a"}}"#), in: .default) == nil)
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
    func send(_ method: String, _ path: String) async throws -> (data: Data, status: Int) {
        var request = URLRequest(url: url.appending(path: path))
        request.httpMethod = method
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

    /// A new device: an empty database in its own folder, syncing with this server.
    func device() throws -> Database {
        try Database(for: [Note.self], root: URL.temporaryDirectory.appending(components: UUID().uuidString, "Database"), server: server)
    }
}

private extension Database {
    /// Each value's title by key in `storage`.
    func titles(in storage: Database.Storage = .default) throws -> [String: String] {
        var titles: [String: String] = [:]
        for row in try execute(#"SELECT key, value FROM "values" WHERE value IS NOT NULL"#, in: storage) {
            guard let key = row[0], let text = row[1], let note = try? JSONDecoder().decode(Note.self, from: Data(text.utf8)) else { continue }
            titles[key] = note.title
        }
        return titles
    }

    /// Whether `storage` has a file.
    func hasFile(_ storage: Database.Storage) throws -> Bool {
        FileManager.default.fileExists(atPath: try #require(url(for: storage)).path(percentEncoded: false))
    }
}

/// Two devices syncing through a real CouchDB server, run one test at a time since they share it.
@Suite(.serialized, .enabled(if: Couch.isAvailable))
struct CouchSyncServerTests {
    private let couch = Couch()

    @Test func aValueReachesTheOtherDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.save([.insert(Note(id: "1", title: "Hello"))])
        try await a.sync()
        try await b.sync()
        #expect(try b.titles() == ["1": "Hello"])
        #expect(try a.pending(in: .default).isEmpty)
    }

    @Test func editsOnBothDevicesEndTheSameOnBoth() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.save([.insert(Note(id: "1", title: "A"))])
        try await a.sync()
        try await b.sync()
        try a.save([.insert(Note(id: "1", title: "From A"))])
        try await a.sync()
        // B edits against the older revision. Its sync fetches A's first, merges, then uploads.
        try b.save([.insert(Note(id: "1", title: "From B"))])
        try await b.sync()
        try await a.sync()
        #expect(try a.titles() == ["1": "From B"])
        #expect(try b.titles() == ["1": "From B"])
        #expect(try a.pending(in: .default).isEmpty)
        #expect(try b.pending(in: .default).isEmpty)
    }

    @Test func aRemovalReachesTheOtherDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.save([.insert(Note(id: "1", title: "A")), .insert(Note(id: "2", title: "B"))])
        try await a.sync()
        try await b.sync()
        try b.save([.remove(Note(id: "1", title: "A"))])
        try await b.sync()
        try await a.sync()
        #expect(try a.titles() == ["2": "B"])
        #expect(try b.pending(in: .default).isEmpty)
    }

    @Test func anUploadAgainstAnOldRevisionIsLeftOut() async throws {
        try await couch.reset()
        let a = try couch.device()
        try a.save([.insert(Note(id: "1", title: "A"))])
        try await a.sync()
        let stale = Database.Change.insert(type: "Note", key: "1", store: .default, json: Data(#"{"id":"1","title":"Old"}"#.utf8), tag: Data("1-stale".utf8))
        let accepted = Mutex<[Database.Row.ID: Data?]?>(nil)
        try await couch.server.send([stale], in: .default, schemas: a.schemas) { tags in accepted.withLock { $0 = tags } }
        #expect(accepted.withLock { $0 }?.isEmpty == true)
    }

    @Test func aNamedStoreIsCreatedAndFoundByTheOtherDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.save([.insert(Note(id: "1", title: "Packing"), store: "Trip ✓ 2026")])
        try await a.sync()
        #expect(try await couch.server.stores() == ["Trip ✓ 2026"])
        try await b.sync()
        #expect(try b.titles(in: "Trip ✓ 2026") == ["1": "Packing"])
    }

    @Test func aStoreDeletedOnTheServerIsRemovedOnEveryDevice() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.save([.insert(Note(id: "1", title: "Packing"), store: "Trip")])
        try await a.sync()
        try await b.sync()
        #expect(try b.hasFile("Trip"))
        try await couch.send("DELETE", try #require(CouchSyncServer.databaseName(for: "Trip")))
        try await a.sync()
        try await b.sync()
        #expect(try !a.hasFile("Trip"))
        #expect(try !b.hasFile("Trip"))
    }

    @Test func manyValuesArriveInPages() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.save((1...1201).map { .insert(Note(id: String($0), title: "Note \($0)")) })
        try await a.sync()
        #expect(try a.pending(in: .default).isEmpty)
        try await b.sync()
        #expect(try b.titles().count == 1201)
        #expect(try b.token(String.self, in: .default) != nil)
    }

    @Test func aSecondSyncFetchesOnlyWhatChanged() async throws {
        try await couch.reset()
        let a = try couch.device(), b = try couch.device()
        try a.save([.insert(Note(id: "1", title: "A"))])
        try await a.sync()
        try await b.sync()
        let first = try #require(try b.token(String.self, in: .default))
        try await b.sync()
        #expect(try b.token(String.self, in: .default) == first)
        try a.save([.insert(Note(id: "2", title: "B"))])
        try await a.sync()
        try await b.sync()
        #expect(try b.token(String.self, in: .default) != first)
        #expect(try b.titles() == ["1": "A", "2": "B"])
    }
}
