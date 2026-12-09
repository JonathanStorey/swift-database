import Foundation
@testable import SwiftDatabase
import Testing

/// A second syncing server, as an app moves from one cloud to another.
private struct OtherServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Token = Int
    typealias Tag = String

    func fetchChanges(into session: Database<OtherServer>.Session) async throws {}
    func sendChanges(from session: Database<OtherServer>.Session) async throws {}
}

/// A server that never syncs, whose zones are optional names, with no name as its default, stored as absent.
private struct UnnamedServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
}

/// A server whose zones are numbers, so it can name neither a missing zone nor a named one.
private struct NumberedServer: SyncableServer {
    typealias Zone = Int
    static let defaultZone: Int = 1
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
        #expect(try cloud.fetch(Note.self, id: "1") == nil, "Local's default zone is a zone like any other here.")
        #expect(try cloud.fetch(Note.self, id: "1", in: Local.defaultZone) == Note(id: "1", title: "A"))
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
            batch.merge(snapshot: .init(id: .init(type: "Note", id: "1", zone: nil), json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01"))
            batch.merge(snapshot: .init(id: .init(type: "Note", id: "2", zone: nil), json: Data(#"{"id":"2","title":"B"}"#.utf8), tag: "02"))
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
        let local = try Database(for: [Note.self], server: UnnamedServer(), file: file)
        try local.transaction { batch in
            batch.insert(Note(id: "1", title: "A"))
            batch.insert(Note(id: "2", title: "B"), in: "work")
        }
        let numbered = try Database(for: [Note.self], server: NumberedServer(), file: file)
        #expect(try numbered.fetch(Note.self, id: "1", in: 1) == Note(id: "1", title: "A"))
        // No other server's tokens, so a zone this server cannot name is kept, unread, rather than deleted.
        #expect(try numbered.ids() == [#"{"id":"1","type":"Note","zone":1}"#, #"{"id":"2","type":"Note","zone":"work"}"#])
        #expect(try numbered.pending().count == 1)
    }

    @Test func anotherServersZonesThisOneCannotNameAreDeleted() throws {
        let cloud = try Database(for: [Note.self], server: KeyedServer(), file: file)
        try cloud.transaction { batch in
            batch.insert(Note(id: "1", title: "A"))
            batch.insert(Note(id: "2", title: "B"), in: "work")
        }
        try Database<KeyedServer>.Session(database: cloud).transaction { $0.save(token: 7) }
        let numbered = try Database(for: [Note.self], server: NumberedServer(), file: file)
        #expect(try numbered.ids() == [#"{"id":"1","type":"Note","zone":1}"#])
        #expect(try numbered.text("SELECT name FROM sync") == [])
    }

    @Test func aValueAlreadyInTheDefaultZoneStays() throws {
        let local = try Database(for: [Note.self], server: UnnamedServer(), file: file)
        try local.transaction { $0.insert(Note(id: "1", title: "Without a zone")) }
        try local.execute(#"INSERT INTO "values" (id, value) VALUES ('{"id":"1","type":"Note","zone":1}', '{"id":"1","title":"In zone 1"}')"#)
        let numbered = try Database(for: [Note.self], server: NumberedServer(), file: file)
        #expect(try numbered.fetch(Note.self, id: "1", in: 1) == Note(id: "1", title: "In zone 1"))
        #expect(try numbered.ids().count == 1)
    }
}
