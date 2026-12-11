import Foundation
import SwiftDatabase
import SwiftDatabaseTesting
import Testing

/// A value with the kinds of properties that most often change on a trip through a server.
private struct Entry: Codable, Identifiable {
    enum Mood: String, Codable, CaseIterable { case happy, sad }

    var id: UUID
    var title: String
    var created: Date
    var amount: Decimal
    var labels: Set<String>
    var scores: [String: Int]
    var mood: Mood?
    @Asset var photo: Data? = nil
}

/// Every scenario of the test kit, played through `TestServer`, which must pass them all.
struct SyncScenarioTests {
    @Test func testServerSupportsEveryScenario() {
        #expect(SyncScenarios<TestServer.Cloud>.supported == SyncScenario.allCases)
    }

    @Test(arguments: SyncScenarios<TestServer.Cloud>.supported)
    func testServerPlays(_ scenario: SyncScenario) async throws {
        try await SyncScenarios(TestServer.Cloud()).run(scenario)
    }

    @Test(arguments: [SyncScenario.roundTrip, .roundTripThroughSync])
    func appTypesRoundTrip(_ scenario: SyncScenario) async throws {
        let types: [any Codable.Type] = [Entry.self, ReferenceTests.Folder.self, ReferenceTests.Tag.self, ReferenceTests.Note.self]
        try await SyncScenarios(TestServer.Cloud(), types: types).run(scenario)
    }

    /// A harness without faults leaves out the scenarios that need one, and says so if asked to run one.
    @Test func aHarnessWithoutFaultsSkipsTheirScenarios() async throws {
        struct Plain: SyncHarness {
            let cloud = TestServer.Cloud()
            func makeServer() -> TestServer { cloud.makeServer() }
        }
        #expect(!SyncScenarios<Plain>.supported.contains(.purge))
        #expect(SyncScenarios<Plain>.supported.contains(.insert))
        let failure = await #expect(throws: SyncScenarioFailure.self) { try await SyncScenarios(Plain()).run(.purge) }
        #expect(failure?.description == "purge failed:\n  Plain cannot bring about a purge")
    }
}
