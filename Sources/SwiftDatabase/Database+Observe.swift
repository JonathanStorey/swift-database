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
    /// The handler runs on the thread that wrote, once the database is free again, so it may read the database. To
    /// update the UI, hop to the main actor. A transaction the server confirmed without changing a value, such as an
    /// upload, is not reported.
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
    /// `body` collected, made by `author`.
    func write(by author: String?, _ body: @Sendable (borrowing Connection, inout Set<Server.Identifier>) throws(Error) -> Void) throws(Error) {
        defer { deliver() }
        try connection.withLock { (connection) throws(Error) in
            var ids: Set<Server.Identifier> = []
            try connection.transaction { (connection) throws(Error) in
                try body(connection, &ids)
            }
            // Queued while the connection is held, so transactions queue in the order they committed.
            guard !ids.isEmpty else { return }
            let transaction = Transaction(ids: ids, author: author)
            observers.withLock { observers in
                guard !observers.handlers.isEmpty else { return }
                observers.queue.append(transaction)
            }
        }
    }

    /// Hands every queued transaction to every observer, in order, unless another caller is already doing so.
    ///
    /// A handler that writes queues its own transaction, which this loop then delivers after the current one.
    private func deliver() {
        let starts = observers.withLock { observers in
            guard !observers.delivering, !observers.queue.isEmpty else { return false }
            observers.delivering = true
            return true
        }
        guard starts else { return }
        while let (transaction, handlers) = observers.withLock({ observers -> (Transaction, [@Sendable (Transaction) -> Void])? in
            guard !observers.queue.isEmpty else {
                observers.delivering = false
                return nil
            }
            return (observers.queue.removeFirst(), observers.handlers.sorted { $0.key < $1.key }.map(\.value))
        }) {
            for handler in handlers { handler(transaction) }
        }
    }

    /// Each observer's handler by the order it was added, and the committed transactions not yet delivered.
    struct Observers {
        var count = 0
        var handlers: [Int: @Sendable (Transaction) -> Void] = [:]
        var queue: [Transaction] = []
        var delivering = false
    }
}
