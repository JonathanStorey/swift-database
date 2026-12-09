import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A server whose zones are optional names, with no name as its default, which the database stores as absent.
private struct Unnamed: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
}

struct LocalDatabaseTests {
    let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Local.sqlite")

    @Test func savesFetchesAndRemovesByID() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        try database.transaction { $0.delete(Note.self, id: "1") }
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.ids().isEmpty)
    }

    @Test func storesTheIdentifierAsSortedJSONWithoutNulls() throws {
        let database = try Database(for: [Note.self], server: Unnamed(), file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try database.transaction { $0.insert(Note(id: "2", title: "B"), in: "work") }
        try database.transaction { $0.insert(Note(id: "3", title: "C"), in: nil) }
        #expect(try database.ids() == [
            #"{"id":"1","type":"Note"}"#,
            #"{"id":"2","type":"Note","zone":"work"}"#,
            #"{"id":"3","type":"Note"}"#,
        ])
    }

    @Test func theSameIDLivesSeparatelyInEachZone() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "Home")) }
        try database.transaction { $0.insert(Note(id: "1", title: "Work"), in: "work") }
        #expect(try database.fetch(Note.self, id: "1")?.title == "Home")
        #expect(try database.fetch(Note.self, id: "1", in: "work")?.title == "Work")
        try database.transaction { $0.delete(Note.self, id: "1", in: "work") }
        #expect(try database.fetch(Note.self, id: "1", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "1")?.title == "Home")
    }

    @Test func aTransactionSavesEverythingOrNothing() throws {
        struct Failure: Error {}
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try database.transaction { batch in
            batch.insert(Note(id: "2", title: "B"))
            batch.delete(Note.self, id: "1")
        }
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        #expect(throws: Failure.self) {
            try database.transaction { batch in
                batch.insert(Note(id: "3", title: "C"))
                throw Failure()
            }
        }
        #expect(try database.fetch(Note.self, id: "3") == nil)
    }

    @Test func removesOneZoneOnly() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A"), in: "work") }
        try database.transaction { $0.insert(Note(id: "1", title: "A"), in: "home") }
        try database.transaction { $0.insert(Note(id: "1", title: "A")) }
        try database.transaction { $0.delete(zone: "work") }
        #expect(try database.fetch(Note.self, id: "1", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "1", in: "home") != nil)
        #expect(try database.fetch(Note.self, id: "1") != nil)
        try database.transaction { $0.delete(zone: Local.defaultZone) }
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.fetch(Note.self, id: "1", in: "home") != nil)
    }

    @Test func aServerThatGainsZonesKeepsWhatWasStored() throws {
        /// The same server before it had zones.
        struct Unzoned: SyncableServer {}
        let before = try Database(for: [Note.self], server: Unzoned(), file: file)
        try before.transaction { $0.insert(Note(id: "1", title: "A")) }
        try before.transaction { $0.insert(Note(id: "2", title: "B"), in: .default) }
        #expect(try before.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        #expect(try before.ids() == [#"{"id":"1","type":"Note"}"#, #"{"id":"2","type":"Note"}"#])

        let zoned = try LocalDatabase(for: [Note.self], file: file)
        #expect(try zoned.ids() == [#"{"id":"1","type":"Note","zone":"Default"}"#, #"{"id":"2","type":"Note","zone":"Default"}"#],
                "Moved to the default zone, which Local names.")
        #expect(try zoned.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try zoned.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        try zoned.transaction { $0.delete(zone: "Default") }
        #expect(try zoned.ids().isEmpty)
    }

    @Test @MainActor func aZoneThatIsNotOptionalNamesItsOwnDefault() throws {
        struct Named: SyncableServer {
            typealias Zone = String
            static let defaultZone: String = "main"
        }
        struct Unzoned: SyncableServer {}
        let database = try Database(for: [Note.self], server: Named(), file: nil)
        try database.transaction { $0.insert(Note(id: "1", title: "A"), in: "work") }
        try database.transaction { $0.insert(Note(id: "2", title: "B")) }
        #expect(try database.fetch(Note.self, id: "1", in: "work") == Note(id: "1", title: "A"))
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.fetch(Note.self, id: "2", in: "main") == Note(id: "2", title: "B"))
        #expect(try database.ids().contains(#"{"id":"2","type":"Note","zone":"main"}"#))
        #expect(try Database<Named>.Context(database).fetch(Note.self, id: "2") == Note(id: "2", title: "B"), "A context reads the default zone too.")
        // A stored identifier without its zone cannot be read as this type.
        #expect(Database<Named>.Snapshot.ID(text: #"{"id":"1","type":"Note"}"#) == nil)
        #expect(Database<Unnamed>.Snapshot.ID(text: #"{"id":"1","type":"Note"}"#)?.zone == .some(nil))
        #expect(LocalDatabase.Snapshot.ID(text: #"{"id":"1","type":"Note"}"#) == nil, "Local names every zone.")
        #expect(Database<Unzoned>.Snapshot.ID(text: #"{"id":"1","type":"Note"}"#)?.zone == .default)
        #expect(Database<Unzoned>.Snapshot.ID(text: #"{"id":"1","type":"Note","zone":"work"}"#) == nil)
    }

    @Test func aNullZoneWrittenByHandIsTheSameAsNone() throws {
        let id = try #require(Database<Unnamed>.Snapshot.ID(text: #"{"id":"1","type":"Note","zone":null}"#))
        #expect(id.text == Database<Unnamed>.Snapshot.ID(type: "Note", id: "1", zone: nil).text)
        #expect(id.text == #"{"id":"1","type":"Note"}"#)
    }

    @Test func aValueTheTypeCannotReadIsFetchedAsMissing() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.execute(#"INSERT INTO "values" (id, value) VALUES ('{"id":"1","type":"Note","zone":"Default"}', '{"id":"1","title":7}')"#)
        #expect(try database.fetch(Note.self, id: "1") == nil)
    }

    @Test func keepsValuesAcrossRelaunch() throws {
        try LocalDatabase(for: [Note.self], file: file).transaction { $0.insert(Note(id: "1", title: "A")) }
        #expect(try LocalDatabase(for: [Note.self], file: file).fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
    }
}
