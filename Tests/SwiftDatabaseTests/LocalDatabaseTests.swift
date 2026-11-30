import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

struct LocalDatabaseTests {
    let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Local.sqlite")

    @Test func savesFetchesAndRemovesByID() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.save(Note(id: "1", title: "A"))
        #expect(try database.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        try database.remove(Note.self, id: "1")
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.ids().isEmpty)
    }

    @Test func storesTheIdentifierAsSortedJSONWithoutNulls() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.save(Note(id: "1", title: "A"))
        try database.save(Note(id: "2", title: "B"), in: "work")
        try database.save(Note(id: "3", title: "C"), in: nil)
        #expect(try database.ids() == [
            #"{"id":"1","type":"Note"}"#,
            #"{"id":"2","type":"Note","zone":"work"}"#,
            #"{"id":"3","type":"Note"}"#,
        ])
    }

    @Test func theSameIDLivesSeparatelyInEachZone() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.save(Note(id: "1", title: "Home"))
        try database.save(Note(id: "1", title: "Work"), in: "work")
        #expect(try database.fetch(Note.self, id: "1")?.title == "Home")
        #expect(try database.fetch(Note.self, id: "1", in: "work")?.title == "Work")
        try database.remove(Note.self, id: "1", in: "work")
        #expect(try database.fetch(Note.self, id: "1", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "1")?.title == "Home")
    }

    @Test func aTransactionSavesEverythingOrNothing() throws {
        struct Failure: Error {}
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.save(Note(id: "1", title: "A"))
        try database.transaction { database in
            database.save(Note(id: "2", title: "B"))
            database.remove(Note.self, id: "1")
        }
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        #expect(throws: Failure.self) {
            try database.transaction { database in
                database.save(Note(id: "3", title: "C"))
                throw Failure()
            }
        }
        #expect(try database.fetch(Note.self, id: "3") == nil)
    }

    @Test func removesOneZoneOnly() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.save(Note(id: "1", title: "A"), in: "work")
        try database.save(Note(id: "1", title: "A"), in: "home")
        try database.save(Note(id: "1", title: "A"))
        try database.remove(zone: "work")
        #expect(try database.fetch(Note.self, id: "1", in: "work") == nil)
        #expect(try database.fetch(Note.self, id: "1", in: "home") != nil)
        #expect(try database.fetch(Note.self, id: "1") != nil)
        try database.remove(zone: nil)
        #expect(try database.fetch(Note.self, id: "1") == nil)
        #expect(try database.fetch(Note.self, id: "1", in: "home") != nil)
    }

    @Test func aServerThatGainsZonesKeepsWhatWasStored() throws {
        /// The same server before it had zones.
        struct Unzoned: SyncableServer {
            typealias Identifier = RecordID<DefaultZone>
            typealias Token = Never
        }
        let before = try Database(for: [Note.self], server: Unzoned(), file: file)
        try before.save(Note(id: "1", title: "A"))
        try before.save(Note(id: "2", title: "B"), in: .default)
        #expect(try before.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        #expect(try before.ids() == [#"{"id":"1","type":"Note"}"#, #"{"id":"2","type":"Note"}"#])

        let zoned = try LocalDatabase(for: [Note.self], file: file)
        #expect(try zoned.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try zoned.fetch(Note.self, id: "2") == Note(id: "2", title: "B"))
        try zoned.remove(zone: nil)
        #expect(try zoned.ids().isEmpty)
    }

    @Test func anIdentifierWithAZoneThatMustBeNamedRequiresIt() throws {
        struct Named: SyncableServer {
            typealias Identifier = RecordID<String>
            typealias Token = Never
        }
        let database = try Database(for: [Note.self], server: Named(), file: nil)
        try database.save(Note(id: "1", title: "A"), in: "work")
        #expect(try database.fetch(Note.self, id: "1", in: "work") == Note(id: "1", title: "A"))
        // A stored identifier without its zone cannot be read as this type.
        #expect(RecordID<String>(text: #"{"id":"1","type":"Note"}"#) == nil)
        #expect(RecordID<String?>(text: #"{"id":"1","type":"Note"}"#)?.zone == .some(nil))
        #expect(RecordID<DefaultZone>(text: #"{"id":"1","type":"Note"}"#)?.zone == .default)
        #expect(RecordID<DefaultZone>(text: #"{"id":"1","type":"Note","zone":"work"}"#) == nil)
    }

    @Test func aNullZoneWrittenByHandIsTheSameAsNone() throws {
        /// An identifier that writes `"zone": null` instead of leaving it out.
        struct Explicit: DatabaseIdentifier {
            let type: String
            let id: JSONRepresentation
            let zone: String?

            init(type: String, id: some Hashable & Codable & Sendable, zone: String?) {
                self.type = type
                self.id = try! JSONRepresentation(id)
                self.zone = zone
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(type, forKey: .type)
                try container.encode(id, forKey: .id)
                try container.encode(zone, forKey: .zone)
            }
        }
        #expect(Explicit(type: "Note", id: "1", zone: nil).text == RecordID<String?>(type: "Note", id: "1", zone: nil).text)
    }

    @Test func aValueTheTypeCannotReadIsFetchedAsMissing() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        try database.execute(#"INSERT INTO "values" (id, value) VALUES ('{"id":"1","type":"Note"}', '{"id":"1","title":7}')"#)
        #expect(try database.fetch(Note.self, id: "1") == nil)
    }

    @Test func keepsValuesAcrossRelaunch() throws {
        try LocalDatabase(for: [Note.self], file: file).save(Note(id: "1", title: "A"))
        #expect(try LocalDatabase(for: [Note.self], file: file).fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
    }
}
