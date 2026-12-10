import Foundation
@testable import SwiftDatabase
import Testing

struct ZoneTests {
    @Test func aZoneOfTheUsersOwnEncodesAsItsBareName() throws {
        let work: Zone = "Work"
        #expect(work == Zone("Work") && work.owner == nil)
        #expect(String(decoding: try JSONEncoder().encode(work), as: UTF8.self) == #""Work""#)
        #expect(try JSONDecoder().decode(Zone.self, from: Data(#""Work""#.utf8)) == work)
        #expect(Zone.default.name == "Default")
    }

    @Test func aSharedZoneEncodesItsOwner() throws {
        let shared = Zone("Team", owner: "someone")
        let json: String = JSONRepresentation(identifier: shared).text
        #expect(json == #"{"name":"Team","owner":"someone"}"#)
        #expect(try JSONDecoder().decode(Zone.self, from: Data(json.utf8)) == shared)
        #expect(shared != "Team", "The same name in another account is another zone.")
    }

    @Test func namesFollowCloudKitsRules() throws {
        #expect(Zone.isValid("Work") && Zone.isValid(String(repeating: "a", count: 255)))
        #expect(!Zone.isValid(""))
        #expect(!Zone.isValid("_defaultZone"), "CloudKit reserves a leading underscore.")
        #expect(!Zone.isValid("Café"), "ASCII only.")
        #expect(!Zone.isValid(String(repeating: "a", count: 256)))
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Zone.self, from: Data(#""_defaultZone""#.utf8)) }
        #expect(Zone("Work") != Zone("work"), "Names compare exactly.")
    }

    /// Found by Chinook Records, whose `Preferences` keeps the zone the library reads: every database holding it failed
    /// to open.
    @Test @MainActor func aValueHoldingAZoneRegisters() throws {
        let database = try LocalDatabase(for: ZoneChoice.self, file: nil)
        try database.transaction { $0.insert(ZoneChoice(zone: "Work", zones: [.default, "Work"]), forKey: "choice") }
        let context = LocalDatabase.Context(database)
        #expect(try context.fetch(forKey: "choice", default: ZoneChoice()) == ZoneChoice(zone: "Work", zones: [.default, "Work"]))
    }

    @Test func aStoredAddressWithoutAZoneCannotBeRead() {
        #expect(LocalDatabase.Snapshot.ID(text: #"{"id":"1","type":"Note"}"#) == nil)
        #expect(LocalDatabase.Snapshot.ID(text: #"{"id":"1","type":"Note","zone":"Work"}"#)?.zone == "Work")
    }
}

private struct ZoneChoice: Codable, Equatable {
    var zone: Zone = .default
    var zones: [Zone] = [.default]
}
