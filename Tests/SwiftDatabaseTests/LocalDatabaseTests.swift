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
        let database = try LocalDatabase(for: [Note.self, Chore.self], file: nil)
        try database.save(Note(id: "1", title: "A"))
        try database.save(Chore(id: .init(zone: "work", name: "a"), title: "A"))
        try database.save(Chore(id: .init(zone: nil, name: "b"), title: "B"))
        #expect(try database.ids() == [
            #"{"id":"1","type":"Note"}"#,
            #"{"id":{"name":"a","zone":"work"},"type":"Chore","zone":"work"}"#,
            #"{"id":{"name":"b"},"type":"Chore"}"#,
        ])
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
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        let work = Chore(id: .init(zone: "work", name: "a"), title: "A")
        let home = Chore(id: .init(zone: "home", name: "a"), title: "A")
        let none = Chore(id: .init(zone: nil, name: "a"), title: "A")
        try database.save([work, home, none])
        try database.remove(zone: "work")
        #expect(try database.fetch(Chore.self, id: work.id) == nil)
        #expect(try database.fetch(Chore.self, id: home.id) == home)
        #expect(try database.fetch(Chore.self, id: none.id) == none)
        try database.remove(zone: nil)
        #expect(try database.fetch(Chore.self, id: none.id) == nil)
        #expect(try database.fetch(Chore.self, id: home.id) == home)
    }

    @Test func anIdentifierThatGainsAZoneKeepsWhatWasStored() throws {
        /// The same server before it had zones.
        struct Unzoned: SyncableServer {
            typealias Identifier = RecordID
            typealias Token = Never
        }
        try Database(for: [Note.self, Chore.self], server: Unzoned(), file: file).save([
            Chore(id: .init(zone: nil, name: "a"), title: "A"),
        ])
        try Database(for: [Note.self], server: Unzoned(), file: file).save(Note(id: "1", title: "A"))

        let zoned = try LocalDatabase(for: [Note.self, Chore.self], file: file)
        #expect(try zoned.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try zoned.fetch(Chore.self, id: .init(zone: nil, name: "a"))?.title == "A")
        try zoned.remove(zone: nil)
        #expect(try zoned.ids().isEmpty)
    }

    @Test func aNullZoneWrittenByHandIsTheSameAsNone() throws {
        /// An identifier that writes `"zone": null` instead of leaving it out.
        struct Explicit: ZonedIdentifier {
            let type: String
            let id: JSONRepresentation
            let zone: String?

            init(type: String, id: some Hashable & Codable & Sendable) {
                self.type = type
                self.id = try! JSONRepresentation(id)
                zone = nil
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(type, forKey: .type)
                try container.encode(id, forKey: .id)
                try container.encode(zone, forKey: .zone)
            }
        }
        #expect(Explicit(type: "Note", id: "1").text == ZonedRecordID<String>(type: "Note", id: "1").text)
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
