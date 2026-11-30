import Foundation
import Synchronization
public import Versioning

extension Database {
    /// Brings the database up to date with the server.
    ///
    /// When the server's account differs from the one last synced, such as after switching or signing out,
    /// everything is removed first, since its values belong to the other account. Each zone the server listed last
    /// time but no longer lists is removed, since it was removed on the server.
    ///
    /// The server then fetches since the saved token, and sends every change it has not confirmed. Fetching first
    /// means each upload carries the server's latest tag. Every page and every confirmation is saved as it arrives,
    /// so a sync that fails resumes where it stopped. Last, the server lists its zones again, so a zone created
    /// during this sync is noticed if it is removed before the next one.
    ///
    /// Overlapping calls share work: while a sync runs, every call waits for one more sync that starts after the
    /// current one ends, so ten calls at once sync at most twice. Each call returns once a sync that started after
    /// the call was made has finished.
    ///
    /// A server whose `Token` is `Never`, such as `Local`, has nothing to fetch or send, so its sync does nothing.
    public func sync() async throws {
        try await coalesced { [self] in
            try follow(account: try await server.account)
            try follow(zones: try await server.allZones)
            try await server.fetch(since: token(), into: Page(database: self))
            try await send()
            try follow(zones: try await server.allZones)
        }
    }

    /// Where a server's fetch saves what it brings, a page at a time.
    public struct Page: Sendable {
        let database: Database

        /// The schema of each registered type, keyed by type name, such as `"Note"`.
        public var schemas: [String: JSONSchema] { database.schemas }

        /// Saves the rows `entities` decode to, removes the values `ids` name, and saves `token`, all together.
        ///
        /// An entity that cannot be decoded is logged and skipped. A token that cannot be encoded is logged and not
        /// saved, so the next sync fetches this page again.
        public func save(_ entities: [Server.Entity], removing ids: [Server.Identifier] = [], through token: Server.Token) throws {
            var rows: [Row] = []
            for entity in entities {
                do { rows += try database.server.decode(entity, schemas: schemas) } catch {
                    database.log("undecodable entity skipped: \(error)")
                }
            }
            rows += ids.map { Row(id: $0, json: nil, tag: nil) }
            let text = try? JSONRepresentation(token).text
            if text == nil { database.log("token cannot be encoded, not saved") }
            try database.save(server: rows, token: text)
        }
    }

    /// Runs `work`, or, while a run is in progress, waits for the one run queued after it.
    ///
    /// Every caller that arrives during a run shares the next one, which starts once the current one ends, so it sees
    /// everything saved before the caller arrived. Its error goes to each of them.
    func coalesced(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let task = runs.withLock { runs in
            if let next = runs.queued { return next.task }
            runs.count += 1
            let id = runs.count
            let previous = runs.running?.task
            let task = Task { [self] in
                defer { finish(id) }
                _ = await previous?.result
                try await work()
            }
            if previous == nil {
                runs.running = (id, task)
            } else {
                runs.queued = (id, task)
            }
            return task
        }
        try await task.value
    }

    /// Ends the run `id`, making the queued run, if any, the running one.
    private func finish(_ id: Int) {
        runs.withLock { runs in
            guard runs.running?.id == id else { return }
            runs.running = runs.queued
            runs.queued = nil
        }
    }

    /// The sync in progress and the one queued after it.
    struct Runs {
        typealias Run = (id: Int, task: Task<Void, any Swift.Error>)

        var count = 0
        var running: Run?
        var queued: Run?
    }

    /// Removes everything when `account` differs from the account last synced, then remembers `account`.
    ///
    /// The first account keeps the values saved before it, so data made while signed out is sent to it.
    func follow(account: Server.Account?) throws(Error) {
        let text = account.map { JSONRepresentation(identifier: $0).text }
        let synced = try execute("SELECT value FROM sync WHERE name = 'account'").first?.first ?? nil
        guard synced != text else { return }
        if synced != nil {
            log("account changed, removed everything")
            try removeAll(keepingValues: false)
        }
        if let text {
            try execute("INSERT OR REPLACE INTO sync (name, value) VALUES ('account', ?)", [text])
        } else {
            try execute("DELETE FROM sync WHERE name = 'account'")
        }
    }

    /// The saved token, or `nil` when there is none or it cannot be decoded.
    func token() throws(Error) -> Server.Token? {
        let text = try execute("SELECT value FROM sync WHERE name = 'token'").first?.first ?? nil
        guard let text else { return nil }
        guard let token = try? JSONDecoder().decode(Server.Token.self, from: Data(text.utf8)) else {
            log("unreadable token, fetching everything")
            return nil
        }
        return token
    }

    /// Sends every change the server has not confirmed, and saves each confirmation as it arrives.
    ///
    /// A row the server cannot encode is logged and stays pending.
    func send() async throws {
        let pending = try pending()
        guard !pending.isEmpty else { return }
        let entities = try encode(pending)
        guard !entities.isEmpty else { return }
        let sent = Dictionary(pending.map { ($0.id.text, $0) }, uniquingKeysWith: { $1 })
        try await server.send(entities) { [self] saved in
            var rows: [Row] = []
            for entity in saved {
                do { rows += try server.decode(entity, schemas: schemas) } catch {
                    log("undecodable saved entity, left pending: \(error)")
                }
            }
            try confirm(rows, sent: sent)
        }
    }

    /// The entities that send `rows`, read while the connection is held so `reading` sees one state.
    private func encode(_ rows: [Row]) throws(Error) -> [Server.Entity] {
        try connection.withLock { (connection) throws(Error) in
            var entities: [Server.Entity] = []
            for row in rows {
                do {
                    entities += try server.encode(row, schemas: schemas) { id throws(Error) in
                        let text = try connection.execute(#"SELECT value FROM "values" WHERE id = ?"#, [id.text]).first?.first ?? nil
                        return text.map { Data($0.utf8) }
                    }
                } catch {
                    log("cannot be encoded, left pending: \(error)", for: row.id)
                }
            }
            return entities
        }
    }
}

extension Database {
    /// Removes every value in `zone`, including changes not sent yet.
    ///
    /// It removes only what is stored here. To remove a zone on the server too, use the server's own method.
    public func remove(zone: Server.Identifier.Zone) throws(Error) {
        try removeValues(in: zone)
    }

    /// Removes each zone in the last list but missing from `listed`, since it was removed on the server, along with
    /// any changes not sent yet, then remembers `listed`.
    ///
    /// A zone never listed is never removed, so an empty list removes nothing.
    func follow(zones listed: Set<Server.Identifier.Zone>) throws(Error) {
        let text = try execute("SELECT value FROM sync WHERE name = 'zones'").first?.first ?? nil
        let remembered = text.flatMap { try? JSONDecoder().decode([Server.Identifier.Zone].self, from: Data($0.utf8)) } ?? []
        for zone in remembered where !listed.contains(zone) {
            log("\(JSONRepresentation(identifier: zone).text) removed on the server, removed here")
            try removeValues(in: zone)
        }
        try execute("INSERT OR REPLACE INTO sync (name, value) VALUES ('zones', ?)", [JSONRepresentation(identifier: Array(listed)).text])
    }
}

extension Database.Page {
    /// Removes every value in `zone`, since it was removed on the server, including changes not sent yet.
    public func remove(zone: Server.Identifier.Zone) throws {
        try database.removeValues(in: zone)
    }
}
