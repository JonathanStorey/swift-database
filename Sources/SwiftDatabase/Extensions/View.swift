#if canImport(SwiftUI)
import CSQLite
public import SwiftUI

extension View {
    /// Opens a database for `types` that syncs with `server`, once, and puts its `mainContext` in the environment, for
    /// the views and their `@Records` properties, as `modelContainer(for:inMemory:isAutosaveEnabled:isUndoEnabled:onSetup:)`
    /// does for SwiftData.
    ///
    /// The database opens the first time any `database(for:)` asks for it, in `Database.defaultFile`, or in memory
    /// when `inMemory`, and `server` is made only then, with its `mainContext` saving as `autosave` says: by default
    /// when the app stops being active, or with `nil` only when the app calls `save()`. The server starts as the
    /// database opens, and the database syncs as `autosync` says: by default two seconds after the app's saves pause,
    /// as the app leaves with changes waiting and as it becomes active, or with `nil` only when the app calls `sync()`,
    /// as a server that schedules itself needs. A start or sync that fails is logged and tried again by the next sync.
    ///
    /// Every later call with the same server and types, from a view or a scene, shares it, so redrawing never reopens
    /// it, every window shares one `mainContext`, and no file ever has two servers syncing it. Asking for the open file
    /// with another server or other types fails. When the database cannot open, such as for a type whose relationships
    /// do not pair, an in-memory database stands in, so the views keep working, and `onSetup` hears the error, as does
    /// the first `onDatabaseError(perform:)` handler a view sets. It never syncs, and nothing saved in it outlasts the
    /// app, so show the user the error.
    ///
    /// ```swift
    /// typealias AppDatabase = Database<CKRecordServer>   // as `LocalDatabase` is for `Local`
    ///
    /// NoteList()
    ///     .database(for: [Note.self, Tag.self], server: CKRecordServer(container: .default()))
    ///
    /// struct NoteList: View {
    ///     @Environment(AppDatabase.Context.self) private var context
    /// }
    /// ```
    public func database<Server: SyncableServer>(
        for types: [any Codable.Type],
        server: @autoclosure () -> Server,
        inMemory: Bool = false,
        autosave: Database<Server>.Context.AutosaveStrategy? = .whenInactive,
        autosync: Database<Server>.SyncStrategy? = .whenIdle(for: .seconds(2)),
        onSetup: @escaping (Result<Database<Server>, DatabaseError>) -> Void = { _ in }
    ) -> some View {
        database(openedDatabase(for: types, server: server, inMemory: inMemory, autosave: autosave, autosync: autosync, onSetup: onSetup))
    }

    /// Opens a `LocalDatabase` for `types`, once, and puts its `mainContext` in the environment, as
    /// `database(for:server:inMemory:autosave:autosync:onSetup:)` describes. It never syncs.
    public func database(
        for types: [any Codable.Type],
        inMemory: Bool = false,
        autosave: LocalDatabase.Context.AutosaveStrategy? = .whenInactive,
        onSetup: @escaping (Result<LocalDatabase, DatabaseError>) -> Void = { _ in }
    ) -> some View {
        database(for: types, server: Local(), inMemory: inMemory, autosave: autosave, onSetup: onSetup)
    }

    /// Puts `database.mainContext` in the environment, for a database the app opened itself, such as one it also syncs
    /// from a background task, as `modelContainer(_:)` does for SwiftData.
    public func database<Server: SyncableServer>(_ database: Database<Server>) -> some View {
        databaseContext(database.mainContext)
    }

    /// Puts `context` in the environment in place of the `mainContext`, for views whose drafts are kept apart from it,
    /// such as a sheet saved or dropped as a whole, and for their `@Records`, `@References`, `@Reference` and `@DataStorage`
    /// properties, as `modelContext(_:)` does for SwiftData.
    ///
    /// ```swift
    /// @State private var editor = AppDatabase.Context(database)
    ///
    /// NoteEditor(id: id)
    ///     .databaseContext(editor)   // Save calls editor.save(), Cancel editor.rollback()
    /// ```
    public func databaseContext<Server: SyncableServer>(_ context: Database<Server>.Context) -> some View {
        environment(context).environment(\.recordsContext, context)
    }

    /// Puts `zone` in the environment, for the `@Records` and `@DataStorage` properties of these views that name no
    /// zone, and for the views' own context calls, which read it as `@Environment(\.databaseZone)`. The nearest one
    /// wins, so a sheet can show a shared zone while the window around it shows the user's own.
    ///
    /// ```swift
    /// NoteList()
    ///     .databaseZone("Work")
    /// ```
    ///
    /// `@References` and `@Reference` read the zone of the value they belong to instead, since a reference lives beside its value.
    public func databaseZone(_ zone: Zone) -> some View {
        environment(\.databaseZone, zone)
    }

    /// Hands `action` each error the environment's context catches where no call of the app's could throw it: an
    /// autosave or autosync that failed, and a write through `@Records`, `@Record`, `@References`, `@Reference` or `@DataStorage`,
    /// such as a full disk, as `onOpenURL(perform:)` hands a view what it can't ask for. The error is logged as well.
    ///
    /// ```swift
    /// @State private var failure: DatabaseError?
    ///
    /// NoteList()
    ///     .onDatabaseError { failure = $0 }
    ///     .alert(isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }), error: failure) {}
    /// ```
    ///
    /// The view shown that appeared last hears each error, and when it disappears, the one shown before it hears them
    /// again. Autosync reports to the `mainContext`'s. Every call that throws, such as `save()`, still throws to its caller only.
    public func onDatabaseError(perform action: @escaping (DatabaseError) -> Void) -> some View {
        modifier(DatabaseErrorHandler(action: action))
    }

    /// Records each change the environment's context makes, so the window's Edit menu, shake to undo and
    /// `@Environment(\.undoManager)` can take it back, as `modelContainer(for:isUndoEnabled:)` does for SwiftData, or
    /// stops recording when `isEnabled` is `false`.
    ///
    /// ```swift
    /// WindowGroup {
    ///     NoteList()
    ///         .databaseUndo()
    /// }
    /// .database(for: [Note.self])
    /// ```
    ///
    /// The context follows the window's undo manager as it changes. Windows share the `mainContext`, so it records with
    /// the manager of the window that became key last, and each window's Edit menu still undoes what was done in it.
    public func databaseUndo(_ isEnabled: Bool = true) -> some View {
        modifier(DatabaseUndo(isEnabled: isEnabled))
    }
}

/// Sets the environment's context to hand its errors to `action` while the view is shown, for
/// `onDatabaseError(perform:)`.
private struct DatabaseErrorHandler: ViewModifier {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    /// Names this view's handler among the context's, kept as long as the view.
    @State private var view: UUID = UUID()
    let action: (DatabaseError) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { context?.errorHandlers.append((view, action)) }
            .onDisappear { context?.errorHandlers.removeAll { $0.view == view } }
    }
}

/// Gives the environment's context the window's undo manager, or none, for `databaseUndo(_:)`.
private struct DatabaseUndo: ViewModifier {
    @Environment(\.recordsContext) private var context: (any RecordsContext)?
    @Environment(\.undoManager) private var undoManager: UndoManager?
    #if os(macOS)
    /// Whether the window is the key or main window, whose Edit menu undoes.
    @Environment(\.appearsActive) private var isActive: Bool
    #else
    @Environment(\.scenePhase) private var phase: ScenePhase
    /// Whether the scene is in front, where shake to undo reaches.
    private var isActive: Bool { phase == .active }
    #endif
    let isEnabled: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: isEnabled ? undoManager : nil, initial: true) { _, manager in context?.undoManager = manager }
            // Windows share the `mainContext`, so the one coming to the front takes it back.
            .onChange(of: isActive) { _, isActive in if isActive { context?.undoManager = isEnabled ? undoManager : nil } }
    }
}

extension Scene {
    /// Opens a database for `types` that syncs with `server`, once, and puts its `mainContext` in the environment of
    /// every window, as `View.database(for:server:inMemory:autosave:autosync:onSetup:)` describes.
    ///
    /// ```swift
    /// WindowGroup { NoteList() }
    ///     .database(for: [Note.self, Tag.self], server: CKRecordServer(container: .default()))
    /// ```
    public func database<Server: SyncableServer>(
        for types: [any Codable.Type],
        server: @autoclosure () -> Server,
        inMemory: Bool = false,
        autosave: Database<Server>.Context.AutosaveStrategy? = .whenInactive,
        autosync: Database<Server>.SyncStrategy? = .whenIdle(for: .seconds(2)),
        onSetup: @escaping (Result<Database<Server>, DatabaseError>) -> Void = { _ in }
    ) -> some Scene {
        database(openedDatabase(for: types, server: server, inMemory: inMemory, autosave: autosave, autosync: autosync, onSetup: onSetup))
    }

    /// Opens a `LocalDatabase` for `types`, once, and puts its `mainContext` in the environment of every window. It never
    /// syncs.
    ///
    /// ```swift
    /// WindowGroup { NoteList() }
    ///     .database(for: [Folder.self, Note.self, Tag.self])
    /// ```
    public func database(
        for types: [any Codable.Type],
        inMemory: Bool = false,
        autosave: LocalDatabase.Context.AutosaveStrategy? = .whenInactive,
        onSetup: @escaping (Result<LocalDatabase, DatabaseError>) -> Void = { _ in }
    ) -> some Scene {
        database(for: types, server: Local(), inMemory: inMemory, autosave: autosave, onSetup: onSetup)
    }

    /// Puts `database.mainContext` in the environment of every window, for a database the app opened itself.
    public func database<Server: SyncableServer>(_ database: Database<Server>) -> some Scene {
        let context: Database<Server>.Context = database.mainContext
        return environment(context).environment(\.recordsContext, context)
    }

    /// Puts `zone` in the environment of every window, as `View.databaseZone(_:)` describes.
    public func databaseZone(_ zone: Zone) -> some Scene {
        environment(\.databaseZone, zone)
    }
}

/// Each database a `database(for:)` modifier opened, keyed by its server type, its type names, and its file's path or
/// `memory`, so every modifier asking for the same database shares it, and so one `mainContext`, however often SwiftUI
/// runs the body that asks.
@MainActor private var openedDatabases: [String: any Sendable] = [:]

/// The database for `types` and `server`, opened on the first call for its key, with its `mainContext` saving as
/// `autosave` says, its server started and syncing as `autosync` says, and shared after.
///
/// The first call reports how the open went to `onSetup` on the next turn of the main actor, never during the body that
/// asked. A file is open with one server and one list of types at a time, so asking for an open file with another
/// fails with `SQLITE_CANTOPEN`. A failed open is replaced by an in-memory database that never syncs: with `types` when
/// only the file failed, else with none.
@MainActor private func openedDatabase<Server: SyncableServer>(
    for types: [any Codable.Type],
    server: () -> Server,
    inMemory: Bool,
    autosave: Database<Server>.Context.AutosaveStrategy?,
    autosync: Database<Server>.SyncStrategy?,
    onSetup: @escaping (Result<Database<Server>, DatabaseError>) -> Void
) -> Database<Server> {
    let file: URL? = inMemory ? nil : Database<Server>.defaultFile
    let place: String = " in " + (file?.path(percentEncoded: false) ?? "memory")
    let key: String = "\(Server.self) for " + types.map { String(reflecting: $0) }.sorted().joined(separator: ", ") + place
    if let database = openedDatabases[key] as? Database<Server> { return database }
    let server: Server = server()
    let database: Database<Server>
    let result: Result<Database<Server>, DatabaseError>
    do throws(DatabaseError) {
        if file != nil, let open = openedDatabases.keys.first(where: { $0.hasSuffix(place) }) {
            throw .table(code: SQLITE_CANTOPEN, message: "Already open as \(open).")
        }
        database = try Database(for: types, server: server, file: file)
        result = .success(database)
    } catch {
        database = (try? Database(for: types, server: server, file: nil)) ?? (try! Database(for: [], server: server, file: nil))
        result = .failure(error)
    }
    database.mainContext.autosave = autosave
    // The views' `onDatabaseError(perform:)` handlers appear after this, so the first one set hears it.
    if case .failure(let error) = result { database.mainContext.unreported = error }
    if case .success = result {
        database.autosync = autosync
        Task { [database] in
            do { try await database.start() } catch { database.log(error, "start failed, tried again by the next sync") }
        }
    }
    openedDatabases[key] = database
    Task { @MainActor in onSetup(result) }
    return database
}
#endif
