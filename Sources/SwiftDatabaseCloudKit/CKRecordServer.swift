#if canImport(CloudKit)
public import CloudKit
public import Foundation
public import Observation
public import SwiftDatabase
import Synchronization

/// Syncs a `Database` with the signed-in user's iCloud through `CKSyncEngine`: one engine for the private database,
/// which holds the user's own zones, and one for the shared database, which holds zones other users shared with them.
///
/// Each value is one record in its zone, named `<type>:<id as JSON>`, whose fields are the value's top-level keys, as
/// `CKRecordEncoder` writes them, and a change sends only the keys that changed. The default zone, `nil`, is the user's own zone
/// named `SwiftDatabase`. A `ZoneID` without an owner is another of the user's own zones, created on its first save,
/// and one with an owner is a zone another user shared with them.
///
/// Call the database's `start()` at launch. From then on the engines sync on their own: after the app's changes, and
/// when a push arrives. `sync()` syncs now and throws what fails. The app needs the iCloud capability with CloudKit
/// and its container, the Remote notifications background mode, and `CKSharingSupported` in its Info.plist to accept
/// shares. Use one server, and one database, per container.
public final class CKRecordServer: SyncableServer {
    public typealias Zone = ZoneID?
    /// One engine's saved state, saved under its database's key: `"private"` or `"shared"`.
    public typealias Token = CKSyncEngine.State.Serialization

    /// A CloudKit zone the app names: the user's own when `owner` is `nil`, otherwise one shared by the user whose
    /// record name is `owner`.
    ///
    /// The name `SwiftDatabase` without an owner is the default zone, which the app names `nil`.
    public struct ZoneID: Hashable, Codable, Sendable {
        public var name: String
        public var owner: String?

        public init(name: String, owner: String? = nil) {
            self.name = name
            self.owner = owner
        }
    }

    /// The container whose private and shared databases the server syncs.
    public let container: CKContainer
    /// What the engines are doing, for the app to show.
    public let status = Status()
    /// The engines, once the database started the server.
    let engines = Mutex<Engines?>(nil)

    /// A server for `container`.
    public init(container: CKContainer = .default()) {
        self.container = container
    }

    /// Starts an engine for the private database and one for the shared database, from the state last saved.
    ///
    /// Every pending value is handed to the engines, so a change saved before the start, or while the last state
    /// was not saved yet, is still sent.
    public func start(session: Database<CKRecordServer>.Session) async throws {
        let engines = Engines(container: container, session: session, status: status)
        // A server started again, such as after a failure, replaces the engines it had.
        self.engines.withLock { $0 = engines }
        try engines.start()
        let account = (try? await container.accountStatus()) ?? .couldNotDetermine
        await MainActor.run { [status] in status.account = account }
    }

    /// Fetches every change now, from the private database, then the shared one, and throws what fails.
    public func fetchChanges(into session: Database<CKRecordServer>.Session) async throws {
        for engine in try started().all { try await engine.fetchChanges() }
    }

    /// Sends every pending change now, to the private database, then the shared one, and throws what fails.
    public func sendChanges(from session: Database<CKRecordServer>.Session) async throws {
        for engine in try started().all { try await engine.sendChanges() }
    }

    /// Removes `zone` and every value in it, on every device, when it is the user's own. When another user shared it,
    /// the user leaves it instead, which removes it only for them.
    public func remove(zone: ZoneID?) async throws {
        let zoneID = Self.zoneID(for: zone)
        guard zoneID.isOwn else { return try await stopSharing(zone: zone) }
        try started().remove(zoneID)
    }

    /// The share of the user's own `zone`, which shares every value in it, saved first when there is none.
    ///
    /// Give it to `UICloudSharingController` or `ShareLink` to invite participants, or set its title and permissions
    /// and save it again. Values the participants save sync to the user like any other.
    public func share(zone: ZoneID?) async throws -> CKShare {
        let zoneID = Self.zoneID(for: zone)
        guard zoneID.isOwn else { throw CKError(.permissionFailure, userInfo: [NSLocalizedDescriptionKey: "Only a zone's owner can share it."]) }
        let database = container.privateCloudDatabase
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            if let share = try await database.record(for: shareID) as? CKShare { return share }
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {}
        // The zone may exist only here so far.
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        let saved = try await database.modifyRecords(saving: [CKShare(recordZoneID: zoneID)], deleting: []).saveResults[shareID]?.get()
        guard let share = saved as? CKShare else { throw CKError(.internalError) }
        return share
    }

    /// Stops sharing `zone`: every participant loses it when it is the user's own, and the user leaves it when
    /// another user shared it, which removes it here.
    public func stopSharing(zone: ZoneID?) async throws {
        let engines = try started()
        let zoneID = Self.zoneID(for: zone)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            _ = try await (zoneID.isOwn ? container.privateCloudDatabase : container.sharedCloudDatabase).deleteRecord(withID: shareID)
        } catch let error as CKError where error.code == .unknownItem {}
        // The zone leaves the shared database, which its next fetch reports.
        if !zoneID.isOwn { try await engines.shared?.fetchChanges() }
    }

    /// Accepts a share the user opened, such as in `windowScene(_:userDidAcceptCloudKitShareWith:)`, and fetches its
    /// zone, whose values then arrive under a `ZoneID` with the sharer as `owner`.
    public func accept(_ metadata: CKShare.Metadata) async throws {
        _ = try await container.accept(metadata)
        try await started().shared?.fetchChanges()
    }

    /// The engines, or an error when the database has not started the server.
    private func started() throws -> Engines {
        guard let engines = engines.withLock({ $0 }) else {
            throw CKError(.internalError, userInfo: [NSLocalizedDescriptionKey: "Call the database's start() before using its server."])
        }
        return engines
    }
}

extension CKRecordServer {
    /// What the server's engines are doing, for the app to show, such as a progress indicator or a sync error.
    ///
    /// It is observable, so SwiftUI updates a view that reads it.
    @MainActor @Observable public final class Status {
        /// Whether either engine is fetching.
        public var isFetching: Bool { !fetching.isEmpty }
        /// Whether either engine is sending.
        public var isSending: Bool { !sending.isEmpty }
        /// Values fetched since the current or last fetch began.
        public internal(set) var fetched = 0
        /// Changes the server confirmed since the current or last send began.
        public internal(set) var sent = 0
        /// Changes the engines are waiting to send. During a large first upload, the database hands them over a
        /// thousand at a time, so more may wait in the database.
        public internal(set) var pending = 0
        /// When a fetch last ended.
        public internal(set) var lastFetch: Date?
        /// When a send last ended.
        public internal(set) var lastSend: Date?
        /// Whether the user is signed in to iCloud.
        public internal(set) var account = CKAccountStatus.couldNotDetermine
        /// What stopped the last fetch or send, such as the network or a full iCloud, or `nil` once one succeeds.
        public internal(set) var error: (any Error)?
        /// Each value iCloud refused for a reason that retrying will not fix. A change to a zone shared read-only is
        /// undone. Any other stays pending with the error's code saved in its row, and is tried again once the app
        /// saves it again.
        public internal(set) var failures: [Database<CKRecordServer>.Row.ID: CKError] = [:]

        /// The databases fetching and sending: `"private"` or `"shared"`.
        var fetching: Set<String> = []
        var sending: Set<String> = []

        nonisolated init() {}
    }
}
#endif
