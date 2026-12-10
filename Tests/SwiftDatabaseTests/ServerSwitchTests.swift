import Foundation
@testable import SwiftDatabase
import Testing

/// A second syncing server, as an app moves from one cloud to another.
private struct OtherServer: SyncableServer {
    typealias Token = Int
    typealias Tag = String

    func fetchChanges(into session: Database<OtherServer>.Session) async throws {}
    func sendChanges(from session: Database<OtherServer>.Session) async throws {}
}

/// One file opened by one server, then another, as an app built on `Local` moves to a cloud server.
struct ServerSwitchTests {
    let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database.sqlite")

    @Test func aLocalFileIsSentWhole() throws {
        let local = try LocalDatabase(for: [Note.self], file: file)
        try local.transaction { batch in
            batch.insert(Note(id: "1", title: "A"))
            batch.insert(Note(id: "2", title: "B"), in: "work")
        }
        let cloud = try Database(for: [Note.self], server: KeyedServer(), file: file)
        #expect(try cloud.fetch(Note.self, id: "1") == Note(id: "1", title: "A"), "Every server shares the default zone.")
        #expect(try cloud.fetch(Note.self, id: "2", in: "work") == Note(id: "2", title: "B"))
        let pending = try cloud.pending()
        #expect(pending.count == 2)
        #expect(pending.allSatisfy { $0.tag == nil })
    }

    @Test func tokensAreKeptForTheServerThatSavedThem() throws {
        let cloud = try Database(for: [Note.self], server: KeyedServer(), file: file)
        try Database<KeyedServer>.Session(database: cloud).transaction { batch in
            batch.save(token: 7)
            batch.save(token: 8, for: "work")
        }
        #expect(try cloud.tokens() == ["": 7, "work": 8])
        #expect(try cloud.text("SELECT name FROM sync ORDER BY name") == [["KeyedServer/"], ["KeyedServer/work"]])
        let reopened = try Database(for: [Note.self], server: KeyedServer(), file: file)
        #expect(try reopened.token() == 7)
    }

    @Test func anotherServerStartsOverWithEveryValue() throws {
        let cloud = try Database(for: [Note.self], server: KeyedServer(), file: file)
        try Database<KeyedServer>.Session(database: cloud).transaction { batch in
            batch.merge(snapshot: .init(id: .init(type: "Note", id: "1", zone: .default), json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01"))
            batch.merge(snapshot: .init(id: .init(type: "Note", id: "2", zone: .default), json: Data(#"{"id":"2","title":"B"}"#.utf8), tag: "02"))
            batch.save(token: 7)
        }
        // A removal only the first server knew of.
        try cloud.transaction { $0.delete(Note.self, id: "2") }
        #expect(try cloud.pending().count == 1)

        let other = try Database(for: [Note.self], server: OtherServer(), file: file)
        #expect(try other.token() == nil)
        #expect(try other.text("SELECT name FROM sync") == [])
        let pending = try other.pending()
        #expect(pending.count == 1)
        #expect(pending.first?.tag == nil)
        #expect(try other.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try other.text(#"SELECT count(*) FROM "values""#) == [["1"]])
    }

    @Test func valuesWithoutAZoneMoveToTheDefaultZone() throws {
        let local = try LocalDatabase(for: [Note.self], file: file)
        try local.execute(#"INSERT INTO "values" (id, value) VALUES ('{"id":"1","type":"Note"}', '{"id":"1","title":"A"}')"#)
        let reopened = try LocalDatabase(for: [Note.self], file: file)
        #expect(try reopened.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try reopened.ids() == [#"{"id":"1","type":"Note","zone":"Default"}"#])
    }

    @Test func zonesAnotherAccountSharedAreDeletedWhenTheServerChanges() throws {
        let cloud = try Database(for: [Note.self], server: KeyedServer(), file: file)
        let session = Database<KeyedServer>.Session(database: cloud)
        let shared: Zone = session.zone(named: "Team", owner: "someone")
        try cloud.transaction { batch in
            batch.insert(Note(id: "1", title: "A"))
            batch.insert(Note(id: "2", title: "B"), in: "Work")
            batch.insert(Note(id: "3", title: "C"), in: shared)
        }
        #expect(try cloud.fetch(Note.self, id: "3", in: shared) == Note(id: "3", title: "C"))
        try session.transaction { $0.save(token: 7) }
        let other = try Database(for: [Note.self], server: OtherServer(), file: file)
        #expect(try other.ids() == [#"{"id":"1","type":"Note","zone":"Default"}"#, #"{"id":"2","type":"Note","zone":"Work"}"#])
        #expect(try other.text("SELECT name FROM sync") == [])
    }

    @Test func aValueAlreadyInTheDefaultZoneStays() throws {
        let local = try LocalDatabase(for: [Note.self], file: file)
        try local.transaction { $0.insert(Note(id: "1", title: "In the default zone")) }
        try local.execute(#"INSERT INTO "values" (id, value) VALUES ('{"id":"1","type":"Note"}', '{"id":"1","title":"Without a zone"}')"#)
        let reopened = try LocalDatabase(for: [Note.self], file: file)
        #expect(try reopened.fetch(Note.self, id: "1") == Note(id: "1", title: "In the default zone"))
        #expect(try reopened.ids().count == 1)
    }
}
