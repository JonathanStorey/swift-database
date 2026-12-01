public import Foundation
import Synchronization
public import Versioning

extension Database {
    /// Brings the database up to date with the server.
    ///
    /// The server fetches its changes, then sends every change it has not confirmed, each through a `Session`.
    /// Fetching first means each upload carries the server's latest tag. Every page and every confirmation is saved
    /// as it arrives, so a sync that fails resumes where it stopped.
    ///
    /// Overlapping calls share work: while a sync runs, every call waits for one more sync that starts after the
    /// current one ends, so ten calls at once sync at most twice. Each call returns once a sync that started after
    /// the call was made has finished.
    ///
    /// A server whose `Token` is `Never`, such as `Local`, has nothing to fetch or send, so its sync does nothing.
    public func sync() async throws {
        try await start()
        try await coalesced { [self] in
            let session = Session(database: self)
            try await server.fetchChanges(into: session)
            try await server.sendChanges(from: session)
        }
    }

    /// Starts the server, such as a sync engine that syncs on its own schedule, once.
    ///
    /// Later calls return once that start ends. A start that throws is tried again by the next call, or by the next
    /// `sync()`, which starts the server first. Call it when the app is ready to sync, so a failure, such as being
    /// signed out, reaches code that can act on it.
    public func start() async throws {
        let task = started.withLock { started in
            if let started { return started }
            let task = Task { [self] in try await server.start(session: Session(database: self)) }
            started = task
            return task
        }
        do { try await task.value } catch {
            started.withLock { if $0 == task { $0 = nil } }
            throw error
        }
    }

    /// What a server sees of the database while it syncs. The app never gets one.
    ///
    /// Each method is the database's own, under the same name. A server may keep its session, such as to save
    /// changes a sync engine delivers between syncs. It does not keep the database alive: once the database is
    /// released, each method throws `DatabaseError.closed`.
    public struct Session: Sendable {
        weak var database: Database?

        /// The schema of each registered type, keyed by type name, such as `"Note"`, or none once closed.
        public var schemas: [String: JSONSchema] { database?.schemas ?? [:] }

        /// The token last saved, or `nil` to fetch everything.
        public func token() throws(Error) -> Server.Token? {
            try open().token()
        }

        /// Changes the saved token in place, such as one engine's part of it, under the database's lock, so two
        /// callers never undo each other's change. `nil` is no token.
        ///
        /// `body` must not use the session or the database, which wait for the lock it holds.
        public func withToken(_ body: @Sendable (inout Server.Token?) -> Void) throws(Error) {
            try open().withToken(body)
        }

        /// Saves rows from the server and `token`, all together, such as a page and the token that ends it. A row
        /// whose `json` is `nil` is a removal.
        public func save(rows: [Row], token: Server.Token) throws(Error) {
            try open().save(rows: rows, token: token)
        }

        /// Saves rows from the server, leaving the token as it is, for a server that saves its token on its own.
        public func save(rows: [Row]) throws(Error) {
            guard !rows.isEmpty else { return }
            try open().save(server: rows)
        }

        /// Every change the server has not confirmed: a row with the JSON of each pending value, and one without JSON
        /// for each local removal, each with its last tag.
        public func pending() throws(Error) -> [Row] {
            try open().pending()
        }

        /// The change for each of `ids` the server has not confirmed, leaving out those with none.
        public func fetch(pending ids: some Collection<Server.Identifier>) throws(Error) -> [Row] {
            try open().fetch(pending: ids)
        }

        /// The stored row for `id`, or `nil` when there is none, such as to follow a relationship while sending. Its
        /// `json` is `nil` for a local removal.
        public func fetch(id: Server.Identifier) throws(Error) -> Row? {
            try open().fetch(id: id)
        }

        /// Confirms each of `rows`, as it was sent, with the server's new tag, and returns those it could not, which
        /// stay pending, such as one whose JSON is not an object. Send those again only after they change.
        @discardableResult
        public func confirm(_ rows: [Row]) throws(Error) -> [Row] {
            try open().confirm(rows)
        }

        /// Returns each of `ids` to its last synced value, dropping its unconfirmed changes, or removes it when it never
        /// synced, such as after the server refused it for good.
        public func revert(_ ids: some Collection<Server.Identifier>) throws(Error) {
            let database = try open()
            try database.revert(ids, by: database.serverAuthor)
        }

        /// Forgets the server's copy of each of `ids`: its tag is dropped and its value is pending as new, such as when
        /// the server lost the record. A local removal is dropped, since there is nothing left to remove.
        public func forget(_ ids: some Collection<Server.Identifier>) throws(Error) {
            let database = try open()
            try database.forget(ids, by: database.serverAuthor)
        }

        /// Removes everything when `account`, such as a user record name, differs from the account last synced, then
        /// remembers `account`. `nil` means signed out.
        public func follow(account: (any Encodable)?) throws(Error) {
            try open().follow(account: account)
        }

        /// Removes each zone in the last list but missing from `zones`, then remembers `zones`.
        public func follow(zones: Set<Server.Zone>) throws(Error) {
            try open().follow(zones: zones)
        }

        /// Removes every value in `zone`, including changes not sent yet, such as when the server removed it.
        public func remove(zone: Server.Zone) throws(Error) {
            let database = try open()
            try database.removeValues(in: zone, by: database.serverAuthor)
        }

        /// Removes everything, or only what the database knows of the server when `keepingValues` is `true`.
        public func removeAll(keepingValues: Bool) throws(Error) {
            let database = try open()
            try database.removeAll(keepingValues: keepingValues, by: database.serverAuthor)
        }

        /// Removes every value in `zone`, or only what the database knows of the server there when `keepingValues`
        /// is `true`, such as after the server lost that zone.
        public func removeAll(keepingValues: Bool, in zone: Server.Zone) throws(Error) {
            let database = try open()
            try database.removeAll(keepingValues: keepingValues, in: zone, by: database.serverAuthor)
        }

        /// Calls `handler` with each committed transaction, in the order they committed, until the returned observer
        /// is released, such as to hear the app's own changes, whose `author` is `nil`.
        public func observe(_ handler: @escaping @Sendable (Transaction) -> Void) throws(Error) -> Observer {
            try open().observe(handler)
        }

        /// The database, or `DatabaseError.closed` once it was released.
        private func open() throws(Error) -> Database {
            guard let database else { throw .closed }
            return database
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
    func follow(account: (any Encodable)?) throws(Error) {
        let text = account.map { JSONRepresentation(identifier: $0).text }
        let synced = try execute("SELECT value FROM sync WHERE name = 'account'").first?.first ?? nil
        guard synced != text else { return }
        if synced != nil {
            log("account changed, removed everything")
            try removeAll(keepingValues: false, by: serverAuthor)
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

    /// Saves rows from the server and `token`, all together.
    ///
    /// A token that cannot be encoded is logged and not saved, so the next sync fetches these rows again.
    func save(rows: [Row], token: Server.Token) throws(Error) {
        let text = try? JSONRepresentation(token).text
        if text == nil { log("token cannot be encoded, not saved") }
        try save(server: rows, token: text)
    }

    /// Changes the saved token in place, in one transaction while holding the connection.
    func withToken(_ body: @Sendable (inout Server.Token?) -> Void) throws(Error) {
        try connection.withLock { (connection) throws(Error) in
            try connection.transaction { (connection) throws(Error) in
                let text = try connection.execute("SELECT value FROM sync WHERE name = 'token'").first?.first ?? nil
                var token = text.flatMap { try? JSONDecoder().decode(Server.Token.self, from: Data($0.utf8)) }
                body(&token)
                guard let token else {
                    try connection.execute("DELETE FROM sync WHERE name = 'token'")
                    return
                }
                guard let text = try? JSONRepresentation(token).text else { return log("token cannot be encoded, not saved") }
                try connection.execute("INSERT OR REPLACE INTO sync (name, value) VALUES ('token', ?)", [text])
            }
        }
    }
}

extension Database {
    /// Removes every value in `zone`, including changes not sent yet.
    ///
    /// It removes only what is stored here. To remove a zone on the server too, use the server's own method.
    public func remove(zone: Server.Zone) throws(Error) {
        try removeValues(in: zone, by: nil)
    }

    /// Removes each zone in the last list but missing from `listed`, since it was removed on the server, along with
    /// any changes not sent yet, then remembers `listed`.
    ///
    /// A zone never listed is never removed, so an empty list removes nothing.
    func follow(zones listed: Set<Server.Zone>) throws(Error) {
        let text = try execute("SELECT value FROM sync WHERE name = 'zones'").first?.first ?? nil
        let remembered = text.flatMap { try? JSONDecoder().decode([Server.Zone].self, from: Data($0.utf8)) } ?? []
        for zone in remembered where !listed.contains(zone) {
            log("\(JSONRepresentation(identifier: zone).text) removed on the server, removed here")
            try removeValues(in: zone, by: serverAuthor)
        }
        try execute("INSERT OR REPLACE INTO sync (name, value) VALUES ('zones', ?)", [JSONRepresentation(identifier: Array(listed)).text])
    }
}
