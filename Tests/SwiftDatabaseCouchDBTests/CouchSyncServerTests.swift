import Testing
@testable import SwiftDatabaseCouchDB

struct CouchMappingTests {
    @Test func everyZoneHasADatabaseNameThatMapsBack() {
        for zone in ["a", "Work", "🎉"] {
            #expect(CouchSyncServer.zone(named: CouchSyncServer.databaseName(for: zone)) == .some(zone))
        }
        #expect(CouchSyncServer.zone(named: "swiftdb_default") == .some(nil))
    }
}
