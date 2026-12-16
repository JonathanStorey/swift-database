import Dispatch
import Synchronization

extension Database {
    /// Changes the database committed together: the values saved or removed, and who made them.
    public struct Transaction: Sendable {
        /// Every value saved or removed.
        public let ids: Set<Snapshot.ID>
        /// Every value the server confirmed without changing it, such as an upload it accepted, whose tag and whether
        /// it is pending changed, so a sync badge reading them can refresh without reading the value again.
        public let confirmed: Set<Snapshot.ID>
        /// Who made the changes: `nil` for the app, or the server's type name, such as `"CKRecordServer"`.
        public let author: String?
    }

    /// Keeps `observe(_:)`'s handler until it is released.
    public final class Observer: Sendable {
        let stop: @Sendable () -> Void

        init(stop: @escaping @Sendable () -> Void) { self.stop = stop }

        deinit { stop() }
    }

    /// Calls `handler` with each committed transaction, in the order they committed, until the returned observer
    /// is released.
    ///
    /// The handler runs after the write returns, on the database's own serial queue, so it may read and write the
    /// database, and a writer never waits for it. To update the UI, hop to the main actor. Every observer, each
    /// context's included, shares that queue, so a handler that does long work hands it to a task of its own, or it
    /// delays every later transaction for every view. A transaction in which the
    /// server only confirmed values, such as an upload it accepted, comes with no `ids` and those values in
    /// `confirmed`. Another connection's commits, such as an app extension's, come as one transaction by the app naming
    /// every stored value, when a context notices them as the app becomes active.
    public func observe(_ handler: @escaping @Sendable (Transaction) -> Void) -> Observer {
        let id = observers.withLock { observers in
            observers.count += 1
            observers.handlers[observers.count] = handler
            return observers.count
        }
        return Observer { [weak self] in
            self?.observers.withLock { _ = $0.handlers.removeValue(forKey: id) }
        }
    }

    /// The author of every change a server makes: its type name.
    var serverAuthor: String { String(describing: Server.self) }

    /// Runs `body` in one SQLite transaction while holding the connection, then hands each observer the identifiers
    /// `body` collected, made by `author`, and returns what `body` returns.
    @discardableResult
    func write<Result: Sendable>(by author: String?, _ body: @Sendable (borrowing Connection, inout Set<Snapshot.ID>) throws(Error) -> Result) throws(Error) -> Result {
        try write(by: author) { (connection, ids, _) throws(Error) -> Result in try body(connection, &ids) }
    }

    /// Runs `body` as `write(by:_:)` does, where `body` also collects the values the server confirmed without changing
    /// them, which observers hear in `Transaction.confirmed`.
    @discardableResult
    func write<Result: Sendable>(by author: String?, _ body: @Sendable (borrowing Connection, inout Set<Snapshot.ID>, inout Set<Snapshot.ID>) throws(Error) -> Result) throws(Error) -> Result {
        try connection.withLock { (connection) throws(Error) -> Result in
            var ids: Set<Snapshot.ID> = []
            var confirmed: Set<Snapshot.ID> = []
            let result = try connection.transaction { (connection) throws(Error) -> Result in
                let result = try body(connection, &ids, &confirmed)
                try removeDroppedAssets(keeping: ids.union(confirmed), in: connection)
                return result
            }
            confirmed.subtract(ids)
            guard !ids.isEmpty || !confirmed.isEmpty, observers.withLock({ observers in
                guard !observers.handlers.isEmpty else { return false }
                observers.waiting += 1
                return true
            }) else { return result }
            // Queued while the connection is held, so transactions are delivered in the order they committed.
            let transaction = Transaction(ids: ids, confirmed: confirmed, author: author)
            delivery.async { [weak self] in self?.deliver(transaction) }
            return result
        }
    }

    /// Hands every observer a transaction naming every stored value when another connection, such as an app
    /// extension's or a second `Database` on the same file, committed since this database last looked, and returns
    /// `PRAGMA data_version`, which only such a commit changes. Observers live in one process, and SQLite says only that
    /// the file changed, so every value may have. Each context asks as the app becomes active.
    @discardableResult
    func noticeOtherConnections() -> String? {
        connection.withLock { connection in
            let version: String? = try? connection.execute("PRAGMA data_version").first?.first as? String
            guard version != connection.dataVersion else { return version }
            connection.dataVersion = version
            let rows = (try? connection.execute(#"SELECT \#(Snapshot.ID.columns) FROM snapshots"#)) ?? []
            let ids: Set<Snapshot.ID> = Set(rows.compactMap { Snapshot.ID(columns: $0) })
            guard !ids.isEmpty, observers.withLock({ observers in
                guard !observers.handlers.isEmpty else { return false }
                observers.waiting += 1
                return true
            }) else { return version }
            // Queued while the connection is held, in order with the transactions this database commits.
            let transaction = Transaction(ids: ids, confirmed: [], author: nil)
            delivery.async { [weak self] in self?.deliver(transaction) }
            return version
        }
    }

    /// Hands `transaction` to every observer, in the order they were added.
    private func deliver(_ transaction: Transaction) {
        let handlers = observers.withLock { $0.handlers.sorted { $0.key < $1.key }.map(\.value) }
        for handler in handlers { handler(transaction) }
        observers.withLock { $0.waiting -= 1 }
    }

    /// Each observer's handler by the order it was added, and how many transactions wait to be delivered, so tests can
    /// wait for them.
    struct Observers {
        var count = 0
        var handlers: [Int: @Sendable (Transaction) -> Void] = [:]
        var waiting = 0
    }
}
