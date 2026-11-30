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
            var token: Token = [:]
            /// Counts each change of `token`, so the latest token is always the one saved last.
            var version = 0
            /// Counts each set of engines, so events from replaced engines are ignored.
            var generation = 0
            var delegate: Delegate?
            /// Each engine, keyed like the token: `"private"` or `"shared"`.
            var engines: [String: CKSyncEngine] = [:]
            var observer: Database<CKRecordServer>.Observer?
            /// The user's own zones known to exist on the server.
            var zones: Set<CKRecordZone.ID> = []
            /// Values iCloud refused for good, not handed to the engines again until the app saves them or relaunches.
            var refused: Set<Identifier> = []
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

        /// Starts both engines from `token`, follows the app's changes, and hands the engines the pending values.
        func start(from token: Token) throws(DatabaseError) {
            // Nothing is being sent yet, so every file left from an earlier launch is stale.
            try? FileManager.default.removeItem(at: files)
            let delegate = state.withLock { state in
                state.token = token
                state.delegate = Delegate(engines: self, generation: state.generation)
                return state.delegate
            }
            if let delegate { makeEngines(from: token, delegate: delegate) }
            let observer = try session.observe { [weak self] transaction in
                // Only the app's own changes: the server's are already on the server.
                guard transaction.author == nil, let self else { return }
                do { try self.track(transaction.ids) } catch { logger.error("Not tracked: \(String(describing: error), privacy: .public)") }
            }
            state.withLock { $0.observer = observer }
            try enroll()
        }

        /// Makes an engine for each database, starting from `token`.
        private func makeEngines(from token: Token, delegate: Delegate) {
            let engines = [
                "private": CKSyncEngine(CKSyncEngine.Configuration(database: container.privateCloudDatabase, stateSerialization: token["private"], delegate: delegate)),
                "shared": CKSyncEngine(CKSyncEngine.Configuration(database: container.sharedCloudDatabase, stateSerialization: token["shared"], delegate: delegate)),
            ]
            state.withLock { $0.engines = engines }
        }

        /// Replaces the engines with new ones that start from nothing, as after the account changed, and ignores
        /// every later event from the old ones.
        private func restart() {
            let delegate = state.withLock { state in
                state.generation += 1
                state.token = [:]
                state.version += 1
                state.zones = []
                state.refused = []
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
                    try save(update.stateSerialization, for: key)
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
                rows = Dictionary(try session.pending().map { (CKRecordServer.recordID(for: $0.id), $0) }, uniquingKeysWith: { first, _ in first })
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

        /// Hands the engines each pending value among `ids`, the app's latest changes, giving a value iCloud refused
        /// another try.
        func track(_ ids: Set<Identifier>) throws(DatabaseError) {
            state.withLock { $0.refused.subtract(ids) }
            track(try session.pending().filter { ids.contains($0.id) })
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

        /// Hands the engines pending values they do not track yet, up to `window`, leaving out those refused for good.
        ///
        /// It waits until the engines track half a window or less, so a large upload reads the database's pending
        /// values once every half window rather than after every batch.
        func enroll() throws(DatabaseError) {
            let tracked = Set(all.flatMap { $0.state.pendingRecordZoneChanges.compactMap(\.changedRecordID) })
            guard tracked.count <= CKRecordServer.window / 2 else { return }
            let refused = state.withLock { $0.refused }
            let rows = try session.pending().lazy
                .filter { !refused.contains($0.id) && !tracked.contains(CKRecordServer.recordID(for: $0.id)) }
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
            try session.remove(zone: CKRecordServer.zone(for: zoneID))
        }

        /// Follows the account: the first one keeps what was saved while signed out and sends it, and signing out or
        /// switching removes everything and starts the engines over.
        private func changeAccount(_ change: CKSyncEngine.Event.AccountChange.ChangeType) async throws {
            switch change {
            case .signIn(let user):
                // Also reported each time engines start from nothing, for the same account.
                try session.follow(account: user.recordName)
                try enroll()
                await report { $0.account = .available }
            case .switchAccounts(_, let user):
                try session.follow(account: user.recordName)
                restart()
                await report { status in
                    status.account = .available
                    status.failures = [:]
                }
            case .signOut:
                try session.follow(account: nil)
                restart()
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
        /// their account, the server lost what it held, so everything is kept and sent again as new.
        private func changeZones(_ changes: CKSyncEngine.Event.FetchedDatabaseChanges) throws(DatabaseError) {
            let added = changes.modifications.map(\.zoneID).filter(\.isOwn)
            state.withLock { $0.zones.formUnion(added) }
            var purged = false, reset = false
            for deletion in changes.deletions {
                state.withLock { _ = $0.zones.remove(deletion.zoneID) }
                switch deletion.reason {
                case .purged: purged = true
                case .encryptedDataReset: reset = true
                default: try session.remove(zone: CKRecordServer.zone(for: deletion.zoneID))
                }
            }
            if purged {
                try session.removeAll(keepingValues: false)
                restart()
            } else if reset {
                try session.removeAll(keepingValues: true)
                restart()
            }
        }

        /// Saves the values and removals the server sent.
        private func fetched(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) async throws {
            var rows = changes.modifications.compactMap { CKRecordServer.row(from: $0.record) }
            rows += changes.deletions.compactMap { CKRecordServer.identifier(for: $0.recordID) }.map { Row(id: $0, json: nil, tag: nil) }
            try save(rows)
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

        /// Confirms what the server saved and removed, and settles what it refused.
        ///
        /// A value changed on the server since its tag merges with the server's and is sent again. A zone of the
        /// user's that was never created is created, then its value sent again. A removal of something already gone is
        /// confirmed. A value gone from the server, or a zone gone from it, is removed here, like any removal the server
        /// sends. Errors the engine retries itself, such as a lost network, are only reported. A full iCloud, or a
        /// batch that failed with others, is sent again, since the engine drops it. Any other refusal is reported per
        /// value, and stays pending without being sent again during this launch.
        private func sent(_ changes: CKSyncEngine.Event.SentRecordZoneChanges) async throws {
            var confirmed: [Row] = [], theirs: [Row] = [], retry: Set<Identifier> = [], refused: [Identifier: CKError] = [:]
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
                    // Removed on the server since its tag.
                    theirs.append(Row(id: id, json: nil, tag: nil))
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
            try session.confirm(confirmed)
            if !theirs.isEmpty { try save(theirs) }
            for zoneID in gone { try session.remove(zone: CKRecordServer.zone(for: zoneID)) }
            let refusedIDs = Set(refused.keys)
            state.withLock { state in
                state.zones.subtract(created)
                state.refused.formUnion(refusedIDs)
            }
            for (id, error) in refused { logger.error("\(id.type, privacy: .public) refused: \(String(describing: error), privacy: .public)") }
            try track(retry)
            let sent = confirmed.map(\.id)
            await report { status in
                status.sent += sent.count
                for id in sent { status.failures[id] = nil }
                status.failures.merge(refused) { $1 }
                if let problem { status.error = problem } else if !sent.isEmpty { status.error = nil }
            }
        }

        /// Saves `rows` from the server with the latest token.
        private func save(_ rows: [Row]) throws(DatabaseError) {
            let (token, version) = state.withLock { ($0.token, $0.version) }
            try session.save(rows, through: token)
            try saveNewer(than: version)
        }

        /// Saves `serialization` as `key`'s state in the token.
        private func save(_ serialization: CKSyncEngine.State.Serialization, for key: String) throws(DatabaseError) {
            let (token, version) = state.withLock { state in
                state.token[key] = serialization
                state.version += 1
                return (state.token, state.version)
            }
            try session.save([], through: token)
            try saveNewer(than: version)
        }

        /// Saves the token again while another engine changed it since `version`, since its save may have come first.
        private func saveNewer(than version: Int) throws(DatabaseError) {
            var version = version
            while let newer = state.withLock({ $0.version == version ? nil : (token: $0.token, version: $0.version) }) {
                try session.save([], through: newer.token)
                version = newer.version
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
