import Foundation
import Synchronization

extension Database {
    /// Brings `storage`, or every store when `nil`, up to date with the server, syncing stores in parallel.
    ///
    /// When the server's account differs from the one last synced, such as after switching or signing out, every
    /// store is removed first, since its values belong to the other account.
    ///
    /// The server then fetches every store at once, since the token saved for that, for a server that cannot fetch
    /// less. Then each store fetches since its own saved token, and sends every change the server has not confirmed.
    /// Fetching first means each upload carries the server's latest tag. Every page and every confirmation is saved
    /// as it arrives, so when one store fails and the rest are cancelled, the next sync resumes each one where it
    /// stopped. Does nothing without a server, and never syncs `.inMemory`.
    ///
    /// A server that lists its stores also removes each store it no longer has, and adds each one the app has never
    /// seen to a sync of every store.
    ///
    /// Overlapping calls share work: while a store syncs, every call for it waits for one more sync that starts after
    /// the current one ends, so ten calls at once sync a store at most twice. Each call returns once a sync that
    /// started after the call was made has finished.
    public func sync(in storage: Storage? = nil) async throws {
        guard let server else { return }
        let listed = try await coalesced(nil) { [self] in
            try follow(account: try await server.account())
            let listed = try await server.stores()
            if let listed { try follow(stores: listed) }
            try await server.fetch(into: self, in: nil)
            return listed
        }
        var fetched: [Storage] = []
        for each in Set(storage.map { [$0] } ?? storages() + (listed ?? [])) where each != .inMemory {
            // A store the server does not have is visited only for what the app saved there.
            let listedOrDefault = each == .default || listed?.contains(each) ?? true
            if try listedOrDefault || store(ifExists: each) != nil {
                fetched.append(each)
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for each in fetched {
                group.addTask {
                    _ = try await self.coalesced(each) {
                        try await server.fetch(into: self, in: each)
                        try await server.send(from: self, in: each)
                        return nil
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// Runs `work` for `key`, or, while a run for `key` is in progress, waits for the one run queued after it.
    ///
    /// Every caller that arrives during a run shares the next one, which starts once the current one ends, so it sees
    /// everything saved before the caller arrived. Its result or error goes to each of them.
    func coalesced(_ key: Storage?, _ work: @escaping @Sendable () async throws -> Set<Storage>?) async throws -> Set<Storage>? {
        let task = runs.withLock { runs in
            if let next = runs.queued[key] { return next.task }
            runs.count += 1
            let id = runs.count
            let previous = runs.running[key]?.task
            let task = Task { [self] in
                defer { finish(key, id) }
                _ = await previous?.result
                return try await work()
            }
            if previous == nil {
                runs.running[key] = (id, task)
            } else {
                runs.queued[key] = (id, task)
            }
            return task
        }
        return try await task.value
    }

    /// Ends the run `id` for `key`, making the queued run, if any, the running one.
    private func finish(_ key: Storage?, _ id: Int) {
        runs.withLock { runs in
            guard runs.running[key]?.id == id else { return }
            runs.running[key] = runs.queued.removeValue(forKey: key)
        }
    }

    /// The syncs in progress: at most one running and one queued for each store, and for every store at once under
    /// `nil`.
    struct Runs {
        typealias Run = (id: Int, task: Task<Set<Storage>?, any Swift.Error>)

        var count = 0
        var running: [Storage?: Run] = [:]
        var queued: [Storage?: Run] = [:]
    }

    /// Removes every store when `account` differs from the account last synced, then remembers `account`.
    ///
    /// The first account keeps the values saved before it, so data made while signed out is sent to it.
    func follow(account: String?) throws(Error) {
        let synced = try store(ifExists: .default)?.connection.withLock { (connection) throws(Error) in
            try connection.execute("SELECT value FROM token WHERE scope = 'account'").first?.first ?? nil
        } ?? nil
        guard synced != account else { return }
        if synced != nil {
            log("account changed, removed every store", in: .default)
            try removeAll(keepingValues: false)
        }
        try store(.default).connection.withLock { (connection) throws(Error) in
            if let account {
                try connection.execute("INSERT OR REPLACE INTO token (scope, value) VALUES ('account', ?)", [account])
            } else {
                try connection.execute("DELETE FROM token WHERE scope = 'account'")
            }
        }
    }

    /// Removes each named store that synced before but is missing from the server's `listed` stores, since it was
    /// removed there, along with any changes the app had not sent.
    ///
    /// A store that never synced is kept, so its values are sent and the server creates it.
    func follow(stores listed: Set<Storage>) throws(Error) {
        for each in storages() where each != .default && each != .inMemory && !listed.contains(each) {
            guard let store = try store(ifExists: each) else { continue }
            let synced = try store.connection.withLock { (connection) throws(Error) in
                try !connection.execute("SELECT 1 FROM token WHERE scope = 'synced'").isEmpty
            }
            guard synced else { continue }
            log("removed on the server, removed here", in: each)
            try removeFiles(of: each)
        }
    }

    /// The token saved for `storage`, or for every store at once when `nil`, or `nil` when there is none or it
    /// cannot be decoded as `type`.
    ///
    /// A store's token is kept in its own file, and the token for every store in the default store's file.
    func token<T: Decodable>(_ type: T.Type, in storage: Storage?) throws(Error) -> T? {
        let file = storage ?? .default
        guard let store = try store(ifExists: file) else { return nil }
        let text = try store.connection.withLock { (connection) throws(Error) in
            try connection.execute("SELECT value FROM token WHERE scope = ?", [storage.tokenScope]).first?.first ?? nil
        }
        guard let text else { return nil }
        guard let token = try? JSONDecoder().decode(type, from: Data(text.utf8)) else {
            log("unreadable \(storage == nil ? "token for every store" : "token"), fetching everything", in: file)
            return nil
        }
        return token
    }

    /// Saves changes from a server and the token that covers them, with the token saved in the same transaction
    /// as `storage`'s changes.
    ///
    /// A token that cannot be encoded is logged and skipped, so the next sync fetches these changes again.
    func save<T: Encodable>(server changes: [Change], token: T, in storage: Storage?) throws(Error) {
        guard let data = try? JSONEncoder().encode(token) else {
            log("token cannot be encoded, not saved", in: storage ?? .default)
            return try save(server: changes)
        }
        try save(changes, fromServer: true, token: (String(decoding: data, as: UTF8.self), storage ?? .default, storage.tokenScope))
    }
}

extension SyncableServer {
    /// Fetches `storage`, or every store at once when `nil`, since its saved token, and saves each page with its
    /// token.
    ///
    /// Inside this extension `Token` is the server's own type, so the saved bytes decode into it.
    func fetch(into database: Database, in storage: Database.Storage?) async throws {
        let token = try database.token(Token.self, in: storage)
        try await fetch(since: token, in: storage, schemas: database.schemas) { changes, newToken in
            try database.save(server: changes, token: newToken, in: storage)
        }
    }

    /// Sends every change in `storage` the server has not confirmed, and saves each confirmation as it arrives.
    func send(from database: Database, in storage: Database.Storage) async throws {
        let changes = try database.pending(in: storage)
        guard !changes.isEmpty else { return }
        let sent = Dictionary(changes.map { ($0.row.id, $0) }, uniquingKeysWith: { $1 })
        try await send(changes, in: storage, schemas: database.schemas) { tags in
            try database.confirm(tags, sent: sent, in: storage)
        }
    }
}

private extension Database.Storage? {
    /// The row a token is kept in: `all` for every store at once, otherwise `store`.
    var tokenScope: String { self == nil ? "all" : "store" }
}
