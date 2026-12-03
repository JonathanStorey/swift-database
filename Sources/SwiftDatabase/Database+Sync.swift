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

        /// The schema of each registered type as `schema(for:)` described it, keyed by type name, such as `"Note"`, or
        /// none once closed.
        public var schemas: [String: Server.Schema] { database?.serverSchemas ?? [:] }

        /// The token saved under `key`, or `nil` to fetch everything. A server with one token leaves out `key`.
        public func token(for key: String = "") throws(Error) -> Server.Token? {
            try open().token(for: key)
        }

        /// Every saved token, by key, such as to find a zone the server no longer lists.
        public func tokens() throws(Error) -> [String: Server.Token] {
            try open().tokens()
        }

        /// Every row with a `revert`, as it is sent: a row with the JSON of each pending value, and one without JSON
        /// for each local removal, each with its `tag`.
        public func pending() throws(Error) -> [Row] {
            try open().pending()
        }

        /// The pending row for each of `ids`, leaving out those with no `revert`.
        public func fetch(pending ids: some Collection<Row.ID>) throws(Error) -> [Row] {
            try open().fetch(pending: ids)
        }

        /// The stored row for `id`, or `nil` when there is none, such as to follow a relationship while sending. Its
        /// `json` is `nil` for a local removal.
        public func fetch(id: Row.ID) throws(Error) -> Row? {
            try open().fetch(id: id)
        }

        /// Runs `body`, then applies every operation it made, in order, in one SQLite transaction, and returns each
        /// row `rebase(row:)` could not move the base to, which stays pending, such as one whose JSON is not an
        /// object. Send those again only after they change.
        ///
        /// When `body` throws, nothing is written.
        @discardableResult
        public func transaction(_ body: (inout Batch) throws(Error) -> Void) throws(Error) -> [Row] {
            var batch = Batch()
            try body(&batch)
            let database = try open()
            let unrebased = try database.apply(batch.operations)
            if batch.operations.contains(where: \.deletesValues) { try database.removeUnusedAssets() }
            return unrebased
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

    /// The token saved under `key`, or `nil` when there is none or it cannot be decoded.
    func token(for key: String = "") throws(Error) -> Server.Token? {
        let text = try execute("SELECT value FROM sync WHERE name = ?", [key]).first?.first ?? nil
        guard let text else { return nil }
        guard let token = try? JSONDecoder().decode(Server.Token.self, from: Data(text.utf8)) else {
            log("unreadable token \(key), fetching everything")
            return nil
        }
        return token
    }

    /// Every token that can be decoded, by key.
    func tokens() throws(Error) -> [String: Server.Token] {
        var tokens: [String: Server.Token] = [:]
        for columns in try execute("SELECT name, value FROM sync") {
            guard let key = columns[0], let text = columns[1] else { continue }
            guard let token = try? JSONDecoder().decode(Server.Token.self, from: Data(text.utf8)) else {
                log("unreadable token \(key), fetching everything")
                continue
            }
            tokens[key] = token
        }
        return tokens
    }
}

extension Database.Session {
    /// The writes a server makes together, applied by the session's `transaction(_:)` in one SQLite transaction, in
    /// the order they were made.
    ///
    /// Each operation is named for the columns it writes. A stored row keeps the current JSON in `value`, the
    /// difference back to the last synced JSON, its base, in `revert`, and the server's version of that base in `tag`.
    /// A row with a `revert` is pending.
    public struct Batch: Sendable {
        var operations: [Operation] = []

        /// Merges `row`, which the server sent: its JSON becomes the base and its tag the `tag`, and any local changes
        /// are merged on top, which may change `value`. A row without JSON is a removal, as `delete(id:)`.
        ///
        /// Each type and property that conforms to `Mergeable` settles its own conflicts, and every remaining conflict
        /// keeps the database's `mergeStrategy` side. A local removal stands against a server edit. JSON equal to
        /// `value`, such as our own upload coming back, ends the pending change without merging. A key the registered
        /// type cannot read, such as another version's change of type, keeps the server's value, and the rest merges.
        /// JSON that is not an object is dropped, but its tag is kept.
        public mutating func merge(row: Database.Row) {
            operations.append(.merge(row))
        }

        /// Moves the base to `row`'s JSON and the `tag` to its tag, leaving `value` as it is, such as when the server
        /// accepted `row` as it was sent. Whatever `value` holds beyond the new base, such as an edit made during the
        /// upload, stays pending.
        ///
        /// A row without JSON or tag moves the base to nothing, so `value` is sent again as new, such as after the
        /// server lost it, and a local removal is dropped, since there is nothing left to remove.
        public mutating func rebase(row: Database.Row) {
            operations.append(.rebase(row))
        }

        /// Sets `value` back to the base and `revert` to `NULL`, keeping the `tag`, such as after the server refused
        /// the change for good. A row that never synced is deleted.
        public mutating func revert(id: Database.Row.ID) {
            operations.append(.revert(id))
        }

        /// Deletes the row the server removed, even one with pending changes, unless the server never had it, such as
        /// one created here since our own removal was sent.
        public mutating func delete(id: Database.Row.ID) {
            operations.append(.delete(id))
        }

        /// Moves the base of every row in `zone` to nothing, as `rebase(row:)` does with an empty row, such as after
        /// the server lost the zone.
        public mutating func rebase(zone: Server.Zone) {
            operations.append(.rebaseZone(zone))
        }

        /// Deletes every row in `zone`, pending or not, such as after the server removed the zone.
        public mutating func delete(zone: Server.Zone) {
            operations.append(.deleteZone(zone))
        }

        /// Moves the base of every row to nothing, as `rebase(zone:)` does for one zone, such as after the server lost
        /// everything. Tokens are left as they are, for the server to save or delete.
        public mutating func rebaseAll() {
            operations.append(.rebaseAll)
        }

        /// Deletes every row and every token, such as after the user signed out.
        public mutating func deleteAll() {
            operations.append(.deleteAll)
        }

        /// Saves `error` in the row for `id`, or clears it when `error` is `nil`, leaving every other column as it is,
        /// such as after the server refused the row for a reason that retrying will not fix. Nothing is saved when
        /// there is no row.
        ///
        /// The bytes are the server's own, such as an error code. Any other write to the row clears them, such as the
        /// app saving the value again, so a server can skip a row with an error until it changes.
        public mutating func save(error: Data?, for id: Database.Row.ID) {
            operations.append(.error(error, id: id))
        }

        /// Saves `token` under `key`, or deletes it when `token` is `nil`. A server with one token leaves out `key`.
        ///
        /// Save a page's token with the page's rows, so a fetch that stops partway resumes after the last page saved.
        public mutating func save(token: Server.Token?, for key: String = "") {
            operations.append(.token(token, key: key))
        }
    }

    /// One write in a `Batch`.
    enum Operation: Sendable {
        case merge(Database.Row)
        case rebase(Database.Row)
        case revert(Database.Row.ID)
        case delete(Database.Row.ID)
        case rebaseZone(Server.Zone)
        case deleteZone(Server.Zone)
        case rebaseAll
        case deleteAll
        case error(Data?, id: Database.Row.ID)
        case token(Server.Token?, key: String)
    }
}

private extension Database.Session.Operation {
    /// Whether this deletes a zone or everything, after which asset files no value names are removed.
    var deletesValues: Bool {
        switch self {
        case .deleteZone, .deleteAll: true
        default: false
        }
    }
}
