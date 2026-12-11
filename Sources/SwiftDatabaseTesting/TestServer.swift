import Foundation
public import SwiftDatabase
import Synchronization

/// A server whose cloud lives in memory, for tests: devices made with one `Cloud` sync with each other, and the cloud
/// brings about every `SyncFault`, so it plays every `SyncScenario`.
///
/// It behaves as a real service does: each record has a version, a save is accepted only when it carries the record's
/// current version, a fetch reports every change since the device's token, and each asset file is copied into the
/// cloud. Use it to test an app's sync without a service, or as a model for a server of your own.
///
/// ```swift
/// let cloud = TestServer.Cloud()
/// let phone = try Database(for: Note.self, server: cloud.makeServer(), file: nil)
/// let mac = try Database(for: Note.self, server: cloud.makeServer(), file: nil)
/// try phone.transaction { $0.insert(note) }
/// try await phone.sync()
/// try await mac.sync()   // mac now has the note
/// ```
public final class TestServer: SyncableServer {
    /// The version of the record a value last synced as.
    public typealias Tag = Int

    /// Where a device's fetches have reached in its account.
    public struct Token: Codable, Sendable {
        /// The account the device fetched from, so a device signed in to another one starts over.
        var account: String
        /// How many times the account lost everything when the device last fetched.
        var wipes: Int
        /// The last change the device fetched, in the account's order of changes.
        var sequence: Int
        /// How many redeliveries the cloud had made when the device last fetched.
        var redeliveries: Int
    }

    /// Why the cloud refused a value for good.
    public struct Failure: Error, Codable, Hashable {
        public var reason: String
    }

    /// The cloud this device syncs with.
    public let cloud: Cloud
    /// The account the device is signed in to, or `nil` when signed out, and whether it is offline.
    let device = Mutex<(account: String?, isOffline: Bool)>(("First", false))

    /// A device's server, signed in to the account named `"First"`.
    public init(cloud: Cloud) {
        self.cloud = cloud
    }

    public func fetchChanges(into session: Database<TestServer>.Session) async throws {
        let account: String = try signedIn(session)
        var token: Token? = try session.token()
        // Another account's values never stay on the device.
        let switched: Bool = token.map { $0.account != account } ?? false
        if switched { token = nil }
        let (records, wipe, latest) = cloud.state.withLock { state in
            let stored: Cloud.Account = state.accounts[account] ?? Cloud.Account()
            // Everything since the token, or everything when there is none or the cloud sends every change again.
            let since: Int = token.flatMap { $0.wipes == stored.wipes && $0.redeliveries == state.redeliveries ? $0.sequence : nil } ?? 0
            let records: [Cloud.Record] = stored.records.values.filter { $0.sequence > since }.sorted { $0.sequence < $1.sequence }
            let wipe: Cloud.Wipe? = token.flatMap { $0.wipes < stored.wipes ? stored.lastWipe : nil }
            return (records, wipe, Token(account: account, wipes: stored.wipes, sequence: stored.sequence, redeliveries: state.redeliveries))
        }
        try session.transaction { batch in
            // A purge deletes the values as the user asked, and a reset sends them again.
            if switched || wipe == .purge {
                batch.deleteAll()
            } else if wipe == .encryptedDataReset {
                batch.rebaseAll()
            }
            for record in records {
                batch.merge(snapshot: Database<TestServer>.Snapshot(id: record.id, json: record.json, tag: record.json == nil ? nil : record.version, modified: record.modified))
            }
            batch.save(token: latest)
        }
    }

    public func sendChanges(from session: Database<TestServer>.Session) async throws {
        let account: String = try signedIn(session)
        // A refused value waits until the app changes it, which clears its failure.
        let pending: [Database<TestServer>.Snapshot] = try session.pending().filter { $0.failure == nil }
        guard !pending.isEmpty else { return }
        let assets: [String: Set<String>] = session.schemas.compactMapValues(\.assetKeys)
        let (saved, refused) = try cloud.state.withLock { state throws in
            var saved: [Cloud.Record] = []
            var refused: [Database<TestServer>.Snapshot.ID] = []
            var stored: Cloud.Account = state.accounts[account] ?? Cloud.Account()
            for snapshot in pending {
                if state.refusesNextSave {
                    state.refusesNextSave = false
                    refused.append(snapshot.id)
                    continue
                }
                let current: Cloud.Record? = stored.records[snapshot.id]
                // A stale version means another device changed the record first, so the next fetch merges it.
                guard (snapshot.tag ?? 0) == current.flatMap({ $0.json == nil ? nil : $0.version }) ?? 0 else { continue }
                stored.sequence += 1
                let json: Data? = try snapshot.json.map { try cloud.keeping(assets[snapshot.id.type] ?? [], in: $0) }
                let record = Cloud.Record(id: snapshot.id, json: json, version: (current?.version ?? 0) + 1, sequence: stored.sequence, modified: snapshot.modified)
                stored.records[snapshot.id] = record
                saved.append(record)
            }
            state.accounts[account] = stored
            return (saved, refused)
        }
        try session.transaction { batch in
            for record in saved {
                batch.rebase(snapshot: Database<TestServer>.Snapshot(id: record.id, json: record.json, tag: record.json == nil ? nil : record.version, modified: record.modified))
            }
            for id in refused {
                batch.save(failure: Failure(reason: "The cloud refused this value."), for: id)
            }
        }
    }

    /// The account the device is signed in to.
    ///
    /// - Throws: `URLError(.notConnectedToInternet)` while offline, or `URLError(.userAuthenticationRequired)` while
    ///   signed out, after deleting every value of the account the device last fetched from, as a real service does.
    private func signedIn(_ session: Database<TestServer>.Session) throws -> String {
        let (account, isOffline) = device.withLock { $0 }
        if isOffline { throw URLError(.notConnectedToInternet) }
        guard let account else {
            if try session.token() != nil { try session.transaction { $0.deleteAll() } }
            throw URLError(.userAuthenticationRequired)
        }
        return account
    }
}

extension TestServer {
    /// The records of every account, shared by every device made from it.
    public final class Cloud: SyncHarness {
        /// One record as the cloud keeps it.
        struct Record: Sendable {
            var id: Database<TestServer>.Snapshot.ID
            /// The record's JSON, or `nil` once deleted.
            var json: Data?
            /// How many times the record was saved.
            var version: Int
            /// When the record last changed, in the account's order of changes.
            var sequence: Int
            /// When the device that saved the record last modified its value.
            var modified: Date?
        }

        /// How an account lost everything.
        enum Wipe: Sendable {
            case purge, encryptedDataReset
        }

        /// One account's records.
        struct Account: Sendable {
            var records: [Database<TestServer>.Snapshot.ID: Record] = [:]
            var sequence: Int = 0
            /// How many times the account lost everything, and how it last did.
            var wipes: Int = 0
            var lastWipe: Wipe?
        }

        struct State: Sendable {
            var accounts: [String: Account] = [:]
            var refusesNextSave: Bool = false
            var redeliveries: Int = 0
        }

        let state = Mutex(State())
        /// The folder of the cloud's copies of asset files, removed with the cloud.
        let files: URL = FileManager.default.temporaryDirectory.appending(path: "TestServer-\(UUID().uuidString)")

        /// An empty cloud.
        public init() {}

        deinit {
            try? FileManager.default.removeItem(at: files)
        }

        public func makeServer() -> TestServer {
            TestServer(cloud: self)
        }

        public static func supports(_ fault: SyncFault) -> Bool { true }

        public func apply(_ fault: SyncFault, to device: TestServer) async throws {
            switch fault {
            case .offline(let isOffline):
                device.device.withLock { $0.isOffline = isOffline }
            case .account(let account):
                device.device.withLock { $0.account = account }
            case .purge, .encryptedDataReset:
                guard let account = device.device.withLock({ $0.account }) else { return }
                state.withLock { state in
                    var stored: Account = state.accounts[account] ?? Account()
                    stored.records = [:]
                    stored.wipes += 1
                    stored.lastWipe = fault == .purge ? .purge : .encryptedDataReset
                    state.accounts[account] = stored
                }
            case .refuseNextSave:
                state.withLock { $0.refusesNextSave = true }
            case .redeliver:
                state.withLock { $0.redeliveries += 1 }
            }
        }

        /// `json` with the file each of `keys` names copied into the cloud, and named there, as a service keeps an
        /// upload apart from the device that sent it.
        func keeping(_ keys: Set<String>, in json: Data) throws -> Data {
            guard !keys.isEmpty, case .object(let object)? = try? JSONDecoder().decode(JSONRepresentation.self, from: json) else { return json }
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            let kept: JSONRepresentation = .object(try object.map { pair in
                guard keys.contains(pair.key), case .string(let text) = pair.value, let url = URL(string: text), url.isFileURL else { return pair }
                let copy: URL = files.appending(path: UUID().uuidString)
                try FileManager.default.copyItem(at: url, to: copy)
                return (key: pair.key, value: .string(copy.absoluteString))
            })
            return Data(kept.description.utf8)
        }
    }
}

private extension JSONSchema {
    /// The top-level properties holding an `@Asset`, or `nil` when there are none.
    var assetKeys: Set<String>? {
        var schema: JSONSchema = self
        while case .annotated(let inner, _) = schema { schema = inner }
        guard case .object(let properties, _) = schema else { return nil }
        let keys: Set<String> = Set(properties.filter { property in
            property.value.annotations.contains { if case .keyword("asset", _) = $0 { true } else { false } }
        }.map(\.key))
        return keys.isEmpty ? nil : keys
    }
}
