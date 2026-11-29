import Foundation
import Synchronization

extension Database {
    /// Brings `storage`, or every store when `nil`, up to date with the server, syncing stores in parallel.
    ///
    /// Each store fetches since its own saved token, then sends every change the server has not confirmed. Fetching
    /// first means each upload carries the server's latest tag. Every page and every confirmation is saved as it
    /// arrives, so when one store fails and the rest are cancelled, the next sync resumes each one where it stopped.
    /// Does nothing without a server, and never syncs `.inMemory`.
    public func sync(in storage: Storage? = nil) async throws {
        guard let server else { return }
        let fetched = (storage.map { [$0] } ?? storages()).filter { $0 != .inMemory }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for each in fetched {
                group.addTask {
                    try await server.fetch(into: self, in: each)
                    try await server.send(from: self, in: each)
                }
            }
            try await group.waitForAll()
        }
    }

    /// The token saved in `storage`, or `nil` when there is none or it cannot be decoded as `type`.
    func token<T: Decodable>(_ type: T.Type, in storage: Storage) throws(Error) -> T? {
        guard let store = try store(ifExists: storage) else { return nil }
        let text = try store.connection.withLock { (connection) throws(Error) in
            try connection.execute("SELECT value FROM token").first?.first ?? nil
        }
        guard let text else { return nil }
        guard let token = try? JSONDecoder().decode(type, from: Data(text.utf8)) else {
            log("unreadable token, fetching everything", in: storage)
            return nil
        }
        return token
    }

    /// Saves changes from a server and the token that covers them, with the token saved in the same transaction
    /// as `storage`'s changes.
    ///
    /// A token that cannot be encoded is logged and skipped, so the next sync fetches these changes again.
    func save<T: Encodable>(server changes: [Change], token: T, in storage: Storage) throws(Error) {
        guard let data = try? JSONEncoder().encode(token) else {
            log("token cannot be encoded, not saved", in: storage)
            return try save(server: changes)
        }
        try save(changes, fromServer: true, token: (String(decoding: data, as: UTF8.self), storage))
    }
}

extension SyncableServer {
    /// Fetches `storage` since its saved token, and saves each page with its token.
    ///
    /// Inside this extension `Token` is the server's own type, so the saved bytes decode into it.
    func fetch(into database: Database, in storage: Database.Storage) async throws {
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
