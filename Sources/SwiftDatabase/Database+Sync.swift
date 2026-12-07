import Synchronization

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
    ///
    /// - Throws: `DatabaseError.server` with whatever the server threw, or a `DatabaseError` from its session as it
    ///   was, such as `.table` for a full disk.
    public func sync() async throws(Error) {
        try await start()
        do {
            try await coalesced { [self] in
                let session = Session(database: self)
                try await server.fetchChanges(into: session)
                // Everything fetched is saved, so a reference without its value is left over, and its deletion goes
                // out with this send.
                try deleteDanglingReferences()
                try await server.sendChanges(from: session)
            }
        } catch let error as Error {
            throw error
        } catch {
            throw .server(error)
        }
    }

    /// Starts the server, such as a sync engine that syncs on its own schedule, once.
    ///
    /// Later calls return once that start ends. A start that throws is tried again by the next call, or by the next
    /// `sync()`, which starts the server first. Call it when the app is ready to sync, so a failure, such as being
    /// signed out, reaches code that can act on it.
    ///
    /// - Throws: `DatabaseError.server` with whatever the server threw, or a `DatabaseError` from its session as it was.
    public func start() async throws(Error) {
        let task = started.withLock { started in
            if let started { return started }
            let task = Task { [self] in try await server.start(session: Session(database: self)) }
            started = task
            return task
        }
        do { try await task.value } catch {
            started.withLock { if $0 == task { $0 = nil } }
            throw error as? Error ?? .server(error)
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
}
