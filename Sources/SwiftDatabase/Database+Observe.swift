import Dispatch
import Synchronization

extension Database {
    /// Changes the database committed together: the values saved or removed, and who made them.
    public struct Transaction: Sendable {
        /// Every value saved or removed.
        public let ids: Set<Server.Identifier>
        /// Who made the changes: `nil` for the app, or the server's type name, such as `"CouchSyncServer"`.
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
    /// database, and a writer never waits for it. To update the UI, hop to the main actor. A transaction the server
    /// confirmed without changing a value, such as an upload, is not reported.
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
    func write<Result: Sendable>(by author: String?, _ body: @Sendable (borrowing Connection, inout Set<Server.Identifier>) throws(Error) -> Result) throws(Error) -> Result {
        try connection.withLock { (connection) throws(Error) -> Result in
            var ids: Set<Server.Identifier> = []
            let result = try connection.transaction { (connection) throws(Error) -> Result in
                try body(connection, &ids)
            }
            guard !ids.isEmpty, observers.withLock({ observers in
                guard !observers.handlers.isEmpty else { return false }
                observers.waiting += 1
                return true
            }) else { return result }
            // Queued while the connection is held, so transactions are delivered in the order they committed.
            let transaction = Transaction(ids: ids, author: author)
            delivery.async { [weak self] in self?.deliver(transaction) }
            return result
        }
    }

    /// Hands `transaction` to every observer, in the order they were added.
    private func deliver(_ transaction: Transaction) {
        let handlers = observers.withLock { $0.handlers.sorted { $0.key < $1.key }.map(\.value) }
        for handler in handlers { handler(transaction) }
        observers.withLock { $0.waiting -= 1 }
    }

    /// Returns once every committed transaction, including those its handlers commit, has been delivered.
    ///
    /// Calling it from a handler never returns.
    func waitForObservers() {
        while observers.withLock({ $0.waiting > 0 }) { delivery.sync {} }
    }

    /// Each observer's handler by the order it was added, and how many transactions wait to be delivered.
    struct Observers {
        var count = 0
        var handlers: [Int: @Sendable (Transaction) -> Void] = [:]
        var waiting = 0
    }
}
