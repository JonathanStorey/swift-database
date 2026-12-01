#if canImport(CloudKit)
import CloudKit
import Foundation
import os
import SwiftDatabase
import Synchronization

let logger = Logger(subsystem: "SwiftDatabase", category: "CKRecordServer")

extension CKRecordServer {
    typealias Row = Database<CKRecordServer>.Row
    typealias Session = Database<CKRecordServer>.Session

    /// The most changes the engines track ahead of sending.
    ///
    /// The database's pending values are the durable list of what to send, so the engines need only a window of it.
    /// A large first upload then never fills the engines' state, which they read and write whole.
    static let window = 1000

    /// The private and shared databases' engines, kept in step with the database.
    ///
    /// The engines' pending changes are rebuilt from the database's pending values at each start, then kept in step
    /// as the app saves. A change saved before the start, or one the engines lost because their state was not saved
    /// before the app quit, is therefore still sent.
    final class Engines: Sendable {
        let container: CKContainer
        let session: Session
        let status: Status
        /// Where a value too large for a record waits as a file until it is sent.
        let files: URL
        let state = Mutex(State())

        struct State {
            /// Counts each set of engines, so events from replaced engines are ignored.
            var generation = 0
            var delegate: Delegate?
            /// Each engine, keyed like its token: `"private"` or `"shared"`.
            var engines: [String: CKSyncEngine] = [:]
            var observer: Database<CKRecordServer>.Observer?
            /// The user's own zones known to exist on the server.
            var zones: Set<CKRecordZone.ID> = []
            /// The files of each record sent as a `jsonAsset`, oldest first, until the server answers for them.
            var spills: [CKRecord.ID: [URL]] = [:]
        }

        init(container: CKContainer, session: Session, status: Status) {
            self.container = container
            self.session = session
            self.status = status
            files = FileManager.default.temporaryDirectory
                .appending(path: "CKRecordServer/\(container.containerIdentifier ?? "default")", directoryHint: .isDirectory)
        }

        /// The engines, private first.
        var all: [CKSyncEngine] {
            state.withLock { state in ["private", "shared"].compactMap { state.engines[$0] } }
        }

        /// The shared database's engine.
        var shared: CKSyncEngine? {
            state.withLock { $0.engines["shared"] }
        }

        /// Starts both engines from the saved token, follows the app's changes, and hands the engines the pending
        /// values.
        func start() throws(DatabaseError) {
            // Nothing is being sent yet, so every file left from an earlier launch is stale.
            try? FileManager.default.removeItem(at: files)
            let tokens = try session.tokens()
            let delegate = state.withLock { state in
                state.delegate = Delegate(engines: self, generation: state.generation)
                return state.delegate
            }
            if let delegate { makeEngines(from: tokens, delegate: delegate) }
            let observer = try session.observe { [weak self] transaction in
                // Only the app's own changes: the server's are already on the server.
                guard transaction.author == nil, let self else { return }
                do { try self.track(transaction.ids) } catch { logger.error("Not tracked: \(String(describing: error), privacy: .public)") }
            }
            state.withLock { $0.observer = observer }
            try enroll()
        }

        /// Makes an engine for each database, starting from its token in `tokens`.
        private func makeEngines(from tokens: [String: Token], delegate: Delegate) {
            let engines = [
                "private": CKSyncEngine(CKSyncEngine.Configuration(database: container.privateCloudDatabase, stateSerialization: tokens["private"], delegate: delegate)),
                "shared": CKSyncEngine(CKSyncEngine.Configuration(database: container.sharedCloudDatabase, stateSerialization: tokens["shared"], delegate: delegate)),
            ]
            state.withLock { $0.engines = engines }
        }

        /// Replaces the engines with new ones that start from nothing, as after the account changed, and ignores
        /// every later event from the old ones.
        private func restart() throws(DatabaseError) {
            try session.transaction { batch in
                batch.save(token: nil, for: "private")
                batch.save(token: nil, for: "shared")
            }
            let delegate = state.withLock { state in
                state.generation += 1
                state.zones = []
                state.spills = [:]
                let delegate = Delegate(engines: self, generation: state.generation)
                state.delegate = delegate
                return delegate
            }
            makeEngines(from: [:], delegate: delegate)
        }

        /// Handles one event from `engine`, then reports how many changes wait to be sent.
        ///
        /// The engines deliver each one's events in order, one at a time, and the two engines' events may interleave.
        func handle(_ event: CKSyncEngine.Event, from engine: CKSyncEngine, generation: Int) async {
            guard state.withLock({ $0.generation == generation }) else { return }
            let key = engine.database.databaseScope.key
            do {
                switch event {
                case .stateUpdate(let update):
                    try session.transaction { $0.save(token: update.stateSerialization, for: key) }
                case .accountChange(let change):
                    // Both engines report the same change: the private one acts for both.
                    if key == "private" { try await changeAccount(change.changeType) }
                case .fetchedDatabaseChanges(let changes):
                    try changeZones(changes)
                case .fetchedRecordZoneChanges(let changes):
                    try await fetched(changes)
                case .sentDatabaseChanges(let changes):
                    await sent(changes)
                case .sentRecordZoneChanges(let changes):
                    try await sent(changes)
                case .willFetchChanges:
                    await report { status in
                        if status.fetching.isEmpty { status.fetched = 0 }
                        status.fetching.insert(key)
                    }
                case .didFetchRecordZoneChanges(let fetched):
                    let error = fetched.error
                    if let error { logger.error("Fetch failed: \(String(describing: error), privacy: .public)") }
                    await report { $0.error = error }
                case .didFetchChanges:
                    await report { status in
                        status.fetching.remove(key)
                        status.lastFetch = .now
                    }
                case .willSendChanges:
                    await report { status in
                        if status.sending.isEmpty { status.sent = 0 }
                        status.sending.insert(key)
                    }
                case .didSendChanges:
                    try enroll()
                    await report { status in
                        status.sending.remove(key)
                        status.lastSend = .now
                    }
                case .willFetchRecordZoneChanges:
                    break
                @unknown default:
                    break
                }
            } catch {
                logger.error("\(String(describing: error), privacy: .public)")
                await report { $0.error = error }
            }
            let pending = all.reduce(0) { $0 + $1.state.pendingRecordZoneChanges.count }
            await report { $0.pending = pending }
        }

        /// The next changes `engine` sends, built from the database's pending values as they are now.
        ///
        /// A change the database no longer has pending, such as a value removed before it ever synced, or one already
        /// confirmed, is dropped from the engine instead of sent.
        func nextBatch(_ context: CKSyncEngine.SendChangesContext, from engine: CKSyncEngine, generation: Int) async -> CKSyncEngine.RecordZoneChangeBatch? {
            guard state.withLock({ $0.generation == generation }) else { return nil }
            let scope = context.options.scope
            let changes = engine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
            guard !changes.isEmpty else { return nil }
            let rows: [CKRecord.ID: Row]
            do {
                let ids = changes.compactMap(\.changedRecordID).compactMap(CKRecordServer.identifier(for:))
                // A row with an error waits for the app to save it again, so it is dropped as stale.
                rows = Dictionary(try session.fetch(pending: ids).filter { $0.error == nil }.map { (CKRecordServer.recordID(for: $0.id), $0) }, uniquingKeysWith: { first, _ in first })
            } catch {
                logger.error("Pending values unreadable: \(String(describing: error), privacy: .public)")
                return nil
            }
            let stale = changes.filter { !$0.isWanted(by: rows) }
            if !stale.isEmpty { engine.state.remove(pendingRecordZoneChanges: stale) }
            let wanted = changes.filter { $0.isWanted(by: rows) }
            guard !wanted.isEmpty else { return nil }
            return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: wanted) { recordID in
                rows[recordID].map { self.spilling(CKRecordServer.record(for: $0, spillingTo: self.files)) }
            }
        }

        /// Hands the engines each pending value among `ids`, such as the app's latest changes. A value iCloud refused
        /// is among them only once the app saved it again, which cleared its error.
        func track(_ ids: Set<Identifier>) throws(DatabaseError) {
            track(try session.fetch(pending: ids).filter { $0.error == nil })
        }

        /// Hands each of `rows` to its zone's engine, as a save, or as a removal when it has no JSON, in place of the
        /// opposite change, and creates each of the user's own zones not known to exist.
        func track(_ rows: [Row]) {
            guard !rows.isEmpty else { return }
            var changes: [String: [CKSyncEngine.PendingRecordZoneChange]] = [:]
            var replaced: [String: [CKSyncEngine.PendingRecordZoneChange]] = [:]
            var zones: Set<CKRecordZone.ID> = []
            for row in rows {
                let recordID = CKRecordServer.recordID(for: row.id)
                let key = recordID.zoneID.key
                let save = CKSyncEngine.PendingRecordZoneChange.saveRecord(recordID)
                let remove = CKSyncEngine.PendingRecordZoneChange.deleteRecord(recordID)
                changes[key, default: []].append(row.json == nil ? remove : save)
                replaced[key, default: []].append(row.json == nil ? save : remove)
                if row.json != nil, recordID.zoneID.isOwn { zones.insert(recordID.zoneID) }
            }
            let (engines, created) = state.withLock { state in
                let created = zones.subtracting(state.zones)
                state.zones.formUnion(created)
                return (state.engines, created)
            }
            if !created.isEmpty {
                engines["private"]?.state.add(pendingDatabaseChanges: created.map { .saveZone(CKRecordZone(zoneID: $0)) })
            }
            for (key, changes) in changes {
                engines[key]?.state.remove(pendingRecordZoneChanges: replaced[key] ?? [])
                engines[key]?.state.add(pendingRecordZoneChanges: changes)
            }
        }

        /// Hands the engines pending values they do not track yet, up to `window`, leaving out those with an error,
        /// which iCloud refused for good, until the app saves them again.
        ///
        /// It waits until the engines track half a window or less, so a large upload reads the database's pending
        /// values once every half window rather than after every batch.
        func enroll() throws(DatabaseError) {
            let tracked = Set(all.flatMap { $0.state.pendingRecordZoneChanges.compactMap(\.changedRecordID) })
            guard tracked.count <= CKRecordServer.window / 2 else { return }
            let rows = try session.pending().lazy
                .filter { $0.error == nil && !tracked.contains(CKRecordServer.recordID(for: $0.id)) }
                .prefix(CKRecordServer.window - tracked.count)
            track(Array(rows))
        }

        /// Removes the user's own zone `zoneID` here, and on the server with the next send.
        func remove(_ zoneID: CKRecordZone.ID) throws(DatabaseError) {
            let engine = state.withLock { state in
                state.zones.remove(zoneID)
                return state.engines["private"]
            }
            if let engine {
                let creations = engine.state.pendingDatabaseChanges.filter { if case .saveZone(let zone) = $0 { zone.zoneID == zoneID } else { false } }
                engine.state.remove(pendingDatabaseChanges: creations)
                engine.state.add(pendingDatabaseChanges: [.deleteZone(zoneID)])
            }
            try session.transaction { $0.delete(zone: CKRecordServer.zone(for: zoneID)) }
        }

        /// Follows the account, as Apple's sample does: signing in keeps what was saved while signed out and sends it,
        /// and signing out or switching deletes everything and starts the engines over.
        ///
        /// The engines remember the account in their state, so an account changed while the app was not running is
        /// reported at the next launch.
        private func changeAccount(_ change: CKSyncEngine.Event.AccountChange.ChangeType) async throws {
            switch change {
            case .signIn:
                // Also reported each time engines start from nothing, for the same account.
                try enroll()
                await report { $0.account = .available }
            case .switchAccounts:
                try session.transaction { $0.deleteAll() }
                try restart()
                await report { status in
                    status.account = .available
                    status.failures = [:]
                }
            case .signOut:
                try session.transaction { $0.deleteAll() }
                try restart()
                await report { status in
                    status.account = .noAccount
                    status.failures = [:]
                }
            @unknown default:
                break
            }
        }

        /// Follows the zones the server added and removed.
        ///
        /// A zone removed on the server is removed here. When the user removed the app's data in Settings, everything
        /// is removed here and the engines start over. When the user reset their encrypted data while recovering
        /// their account, the server lost what it held in each zone reset, so its values are kept and sent again as
        /// new, and the engines start over.
        private func changeZones(_ changes: CKSyncEngine.Event.FetchedDatabaseChanges) throws(DatabaseError) {
            let added = changes.modifications.map(\.zoneID).filter(\.isOwn)
            state.withLock { $0.zones.formUnion(added) }
            let deleted = changes.deletions.map(\.zoneID)
            state.withLock { $0.zones.subtract(deleted) }
            var purged = false, reset = false
            try session.transaction { batch in
                for deletion in changes.deletions {
                    let zone = CKRecordServer.zone(for: deletion.zoneID)
                    switch deletion.reason {
                    case .purged:
                        purged = true
                    case .encryptedDataReset:
                        batch.rebase(zone: zone)
                        reset = true
                    default:
                        batch.delete(zone: zone)
                    }
                }
                if purged { batch.deleteAll() }
            }
            if purged || reset { try restart() }
        }

        /// Saves the values and removals the server sent.
        private func fetched(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) async throws {
            var rows = changes.modifications.compactMap { CKRecordServer.row(from: $0.record) }
            rows += changes.deletions.compactMap { CKRecordServer.identifier(for: $0.recordID) }.map { Row(id: $0, json: nil, tag: nil) }
            try session.transaction { batch in
                for row in rows { batch.merge(row: row) }
            }
            let count = rows.count
            await report { $0.fetched += count }
        }

        /// Follows the zones the server saved, so a zone that failed is created again with its next value.
        private func sent(_ changes: CKSyncEngine.Event.SentDatabaseChanges) async {
            let saved = changes.savedZones.map(\.zoneID), failed = changes.failedZoneSaves.map(\.zone.zoneID)
            state.withLock { state in
                state.zones.formUnion(saved)
                state.zones.subtract(failed)
            }
            if let error = changes.failedZoneSaves.first?.error {
                logger.error("Zone not saved: \(String(describing: error), privacy: .public)")
                await report { $0.error = error }
            }
        }

        /// Confirms what the server saved and removed, and settles what it refused, as Apple's sample does.
        ///
        /// - A value changed on the server since its tag merges with the server's and is sent again.
        /// - A value the server lost since its tag is sent again as new.
        /// - A zone of the user's that was never created is created, then its value sent again.
        /// - A removal of something already gone is confirmed.
        /// - A zone gone from the server is removed here, like any removal the server sends.
        /// - A change to a zone shared read-only is undone.
        /// - Errors the engine retries itself, such as a lost network, are only reported.
        /// - A full iCloud, or a batch that failed with others, is sent again, since the engine drops it.
        /// - Any other refusal is reported per value, and stays pending without being sent again during this launch.
        private func sent(_ changes: CKSyncEngine.Event.SentRecordZoneChanges) async throws {
            var confirmed: [Row] = [], theirs: [Row] = [], retry: Set<Identifier> = [], refused: [Identifier: CKError] = [:]
            var lost: Set<Identifier> = [], readOnly: Set<Identifier> = []
            var created: Set<CKRecordZone.ID> = [], gone: Set<CKRecordZone.ID> = []
            var problem: CKError?
            for record in changes.savedRecords {
                // What was sent, never what the app saved since, which stays pending.
                let spilled = unspill(record.recordID)
                guard let id = CKRecordServer.identifier(for: record.recordID), let json = CKRecordServer.json(of: record) ?? spilled else { continue }
                confirmed.append(Row(id: id, json: json, tag: record.systemFields))
            }
            for recordID in changes.deletedRecordIDs {
                if let id = CKRecordServer.identifier(for: recordID) { confirmed.append(Row(id: id, json: nil, tag: nil)) }
            }
            for (recordID, error) in changes.failedRecordDeletes {
                guard let id = CKRecordServer.identifier(for: recordID) else { continue }
                switch error.code {
                case .unknownItem, .zoneNotFound, .userDeletedZone:
                    confirmed.append(Row(id: id, json: nil, tag: nil))
                case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated,
                     .accountTemporarilyUnavailable, .requestRateLimited, .operationCancelled:
                    problem = error
                case .quotaExceeded, .limitExceeded, .batchRequestFailed:
                    if error.code == .quotaExceeded { problem = error }
                    retry.insert(id)
                default:
                    refused[id] = error
                }
            }
            for failure in changes.failedRecordSaves {
                let record = failure.record, error = failure.error
                _ = unspill(record.recordID)
                guard let id = CKRecordServer.identifier(for: record.recordID) else { continue }
                let zoneID = record.recordID.zoneID
                switch error.code {
                case .serverRecordChanged:
                    if let server = error.serverRecord, let row = CKRecordServer.row(from: server) { theirs.append(row) }
                    retry.insert(id)
                case .zoneNotFound where zoneID.isOwn && record.recordChangeTag == nil:
                    // A new value in a zone never created.
                    created.insert(zoneID)
                    retry.insert(id)
                case .zoneNotFound, .userDeletedZone:
                    // Removed on the server, or no longer shared with the user, which the next fetch also reports.
                    gone.insert(zoneID)
                case .unknownItem:
                    lost.insert(id)
                    retry.insert(id)
                case .permissionFailure where !zoneID.isOwn:
                    readOnly.insert(id)
                    refused[id] = error
                case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated,
                     .accountTemporarilyUnavailable, .requestRateLimited, .operationCancelled:
                    problem = error
                case .quotaExceeded, .limitExceeded, .batchRequestFailed:
                    if error.code == .quotaExceeded { problem = error }
                    retry.insert(id)
                default:
                    refused[id] = error
                }
            }
            let unconfirmed = Set(try session.transaction { batch in
                for row in confirmed { batch.rebase(row: row) }
                for row in theirs { batch.merge(row: row) }
                // Onto nothing, so each is sent again as new.
                for id in lost { batch.rebase(row: Row(id: id, json: nil, tag: nil)) }
                for id in readOnly { batch.revert(id: id) }
                for zoneID in gone { batch.delete(zone: CKRecordServer.zone(for: zoneID)) }
            }.map(\.id))
            for id in unconfirmed { logger.error("\(id.type, privacy: .public) not confirmed, not sent again") }
            // Saved as errors, so they wait for the app to save them again, even across launches. A change to a zone
            // shared read-only was reverted instead.
            let failed = refused.filter { !readOnly.contains($0.key) }.mapValues(\.code)
                .merging(unconfirmed.map { ($0, CKError.Code.invalidArguments) }) { first, _ in first }
            if !failed.isEmpty {
                try session.transaction { batch in
                    for (id, code) in failed { batch.save(error: Data(String(code.rawValue).utf8), for: id) }
                }
            }
            state.withLock { $0.zones.subtract(created) }
            for (id, error) in refused { logger.error("\(id.type, privacy: .public) refused: \(String(describing: error), privacy: .public)") }
            try track(retry)
            let sent = confirmed.map(\.id).filter { !unconfirmed.contains($0) }
            await report { status in
                status.sent += sent.count
                for id in sent { status.failures[id] = nil }
                status.failures.merge(refused) { $1 }
                if let problem { status.error = problem } else if !sent.isEmpty { status.error = nil }
            }
        }

        /// Remembers the file `record` sends as its `jsonAsset`, if any, until the server answers for it.
        private func spilling(_ record: CKRecord) -> CKRecord {
            if let file = (record["jsonAsset"] as? CKAsset)?.fileURL {
                state.withLock { $0.spills[record.recordID, default: []].append(file) }
            }
            return record
        }

        /// The JSON of the oldest file sent for `recordID`, which is removed, since the server answers for a record's
        /// sends in the order they were made.
        private func unspill(_ recordID: CKRecord.ID) -> Data? {
            let file = state.withLock { state -> URL? in
                guard var files = state.spills[recordID], !files.isEmpty else { return nil }
                let file = files.removeFirst()
                state.spills[recordID] = files.isEmpty ? nil : files
                return file
            }
            guard let file else { return nil }
            defer { try? FileManager.default.removeItem(at: file) }
            return try? Data(contentsOf: file)
        }

        /// Applies `change` to the status, on the main actor.
        private func report(_ change: @escaping @MainActor @Sendable (Status) -> Void) async {
            let status = status
            await MainActor.run { change(status) }
        }
    }

    /// Hands the engines' events to `engines`, without keeping them alive, and only while they are its current
    /// `generation`.
    final class Delegate: CKSyncEngineDelegate {
        weak let engines: Engines?
        let generation: Int

        init(engines: Engines, generation: Int) {
            self.engines = engines
            self.generation = generation
        }

        func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
            await engines?.handle(event, from: syncEngine, generation: generation)
        }

        func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
            await engines?.nextBatch(context, from: syncEngine, generation: generation)
        }
    }
}

extension CKRecordZone.ID {
    /// Whether the zone is the user's own, in the private database, rather than shared with them.
    var isOwn: Bool { ownerName == CKCurrentUserDefaultName }

    /// The key of the zone's database in the token and among the engines.
    var key: String { isOwn ? "private" : "shared" }
}

private extension CKDatabase.Scope {
    /// The key of the database in the token and among the engines.
    var key: String { self == .shared ? "shared" : "private" }
}

private extension CKSyncEngine.PendingRecordZoneChange {
    /// The record this change saves or removes.
    var changedRecordID: CKRecord.ID? {
        switch self {
        case .saveRecord(let recordID), .deleteRecord(let recordID): recordID
        @unknown default: nil
        }
    }

    /// Whether `rows`, the database's pending values by record, still ask for this change.
    func isWanted(by rows: [CKRecord.ID: Database<CKRecordServer>.Row]) -> Bool {
        switch self {
        case .saveRecord(let recordID): rows[recordID]?.json != nil
        case .deleteRecord(let recordID): rows[recordID].map { $0.json == nil } ?? false
        @unknown default: true
        }
    }
}
#endif
