import Foundation
import Synchronization
#if os(iOS) || os(tvOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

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

extension Database {
    /// When a database syncs on its own, as `Context.AutosaveStrategy` says when a context saves.
    public enum SyncStrategy: Hashable, Sendable {
        /// Syncs once the app's own changes pause for `duration`, so a burst of saves syncs once, after the pause. A
        /// change waiting when the app stops being active, or saved while it is inactive, such as by an autosave on the
        /// way out, syncs at once. It also syncs as the app becomes active, as `.whenActive` does.
        case whenIdle(for: Duration)
        /// Syncs as the app becomes active, launch included: on iOS, iPadOS, visionOS and tvOS when its first window
        /// comes forward, and on macOS when it becomes the active app. Nowhere else, such as on Linux.
        case whenActive
    }

    /// When this database syncs on its own, or `nil` to sync only when `sync()` is called, as a context's `autosave`
    /// says when it saves. A database the app opens itself starts with `nil`, and a `database(for:server:)` modifier
    /// sets it, by default to `.whenIdle(for: .seconds(2))`.
    ///
    /// ```swift
    /// database.autosync = .whenActive   // fetch as the app comes forward, send what the app saved then too
    /// ```
    ///
    /// Only the app's own changes count, never what the server saved. An automatic sync that fails is logged, and the
    /// next change or activation tries again. An app that must hear a failure calls `sync()` itself. Where the system
    /// suspends an app that leaves, on iOS, iPadOS, tvOS, visionOS and watchOS, each automatic sync asks it for
    /// background time, so one that starts as the app leaves can finish. A Mac app keeps running.
    ///
    /// A server whose `Token` is `Never`, such as `Local`, has nothing to sync, so this stays `nil`. A server that
    /// schedules itself, such as one built on `CKSyncEngine`, needs only `start()`, which the modifier calls.
    public var autosync: SyncStrategy? {
        get { autosyncing.withLock { $0.strategy } }
        set {
            guard Server.Token.self != Never.self else { return }
            autosyncing.withLock { autosync in
                autosync.strategy = newValue
                autosync.wait?.cancel()
                autosync.wait = nil
                // What tells when to sync is followed from the first strategy on, and asks the strategy each time.
                guard newValue != nil, autosync.observer == nil else { return }
                autosync.observer = observe { [weak self] transaction in
                    if transaction.author == nil { self?.appChanged() }
                }
                #if os(iOS) || os(tvOS) || os(visionOS)
                let names: [(Notification.Name, isActive: Bool)] = [(UIApplication.didBecomeActiveNotification, true),
                                                                    (UIApplication.willResignActiveNotification, false)]
                #elseif os(macOS)
                let names: [(Notification.Name, isActive: Bool)] = [(NSApplication.didBecomeActiveNotification, true),
                                                                    (NSApplication.willResignActiveNotification, false)]
                #else
                let names: [(Notification.Name, isActive: Bool)] = []
                #endif
                autosync.activations = names.map { name, isActive in
                    NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                        self?.appBecame(active: isActive)
                    }
                }
            }
        }
    }

    /// Follows a change the app committed: a `.whenIdle` wait starts again, or, while the app is inactive, the change
    /// syncs at once.
    func appChanged() {
        let syncsNow: Bool = autosyncing.withLock { autosync in
            guard case .whenIdle(let duration)? = autosync.strategy else { return false }
            autosync.wait?.cancel()
            guard autosync.isActive else { return true }
            autosync.wait = Task { [weak self] in
                do { try await Task.sleep(for: duration) } catch { return }
                self?.syncAutomatically()
            }
            return false
        }
        if syncsNow { syncAutomatically() }
    }

    /// Follows the app becoming active, which syncs, or stopping, which syncs a change that waits.
    func appBecame(active isActive: Bool) {
        let syncs: Bool = autosyncing.withLock { autosync in
            autosync.isActive = isActive
            guard autosync.strategy != nil else { return false }
            // Only `.whenIdle` leaves a change waiting.
            return isActive || autosync.wait != nil
        }
        if syncs { syncAutomatically() }
    }

    /// Syncs for `autosync`, ending any `.whenIdle` wait, and logs a failure, so the next trigger tries again.
    ///
    /// Where the system suspends an app that leaves, the sync runs inside an expiring activity, so the system gives the
    /// app time to finish it. When that time runs out, the sync is cancelled, and since every page and confirmation is
    /// saved as it arrives, the next sync resumes where it stopped. macOS has no expiring activity, since an inactive
    /// Mac app keeps running.
    func syncAutomatically() {
        autosyncing.withLock { autosync in
            autosync.wait?.cancel()
            autosync.wait = nil
        }
        #if os(iOS) || os(tvOS) || os(visionOS) || os(watchOS)
        let finished = DispatchSemaphore(value: 0)
        let task = Task { [weak self] in
            defer { finished.signal() }
            do throws(DatabaseError) { try await self?.sync() } catch { await self?.report(error, "autosync failed, tried again at the next change or activation") }
        }
        // The activity lasts while its block runs, so the block waits for the sync. When the time runs out, the block
        // runs again, with `expired`, and ends the wait.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Syncing changes") { expired in
            guard !expired else {
                task.cancel()
                finished.signal()
                return
            }
            finished.wait()
        }
        #else
        Task { [weak self] in
            do throws(DatabaseError) { try await self?.sync() } catch { await self?.report(error, "autosync failed, tried again at the next change or activation") }
        }
        #endif
    }

    /// Reports `error`, caught syncing on its own as `text` says, as `log(_:_:)` does, and hands it to what
    /// `onDatabaseError(perform:)` set on `mainContext`, since no call of the app's could throw it.
    func report(_ error: DatabaseError, _ text: String) async {
        log(error, text)
        guard let context: Context = _mainContext.withLock({ $0 }) else { return }
        await MainActor.run { context.errorHandlers.last?.action(error) }
    }

    /// What `autosync` holds, and what it follows to know when to sync.
    struct Autosync {
        var strategy: SyncStrategy?
        /// Follows the app's own transactions, from the first strategy on.
        var observer: Observer?
        /// The observers of the app becoming active and stopping, removed as the database is released.
        var activations: [any NSObjectProtocol] = []
        /// The wait before a `.whenIdle` sync, restarted by each change the app commits, or `nil` while no change waits.
        var wait: Task<Void, Never>?
        /// Whether the app is active, as it last said. A database opens as if it were.
        var isActive: Bool = true
    }
}
