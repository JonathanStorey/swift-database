#if canImport(SwiftUI)
public import SwiftUI

extension View {
    /// Opens a database for `types` that syncs with `server`, once, and puts its `mainContext` in the environment, as
    /// `modelContainer(for:inMemory:isAutosaveEnabled:isUndoEnabled:onSetup:)` does for SwiftData.
    ///
    /// The database opens the first time the view needs it, in `Database.defaultFile`, or in memory when `inMemory`,
    /// and `server` is made only then, so redrawing the view never reopens either. When the database cannot open, such
    /// as for a type whose relationships do not pair, the view gets an in-memory database instead, so it keeps working,
    /// and `onSetup` hears the error.
    ///
    /// ```swift
    /// NoteList()
    ///     .database(for: [Note.self, Tag.self], server: CKRecordServer(container: .default()))
    ///
    /// struct NoteList: View {
    ///     @Environment(Database<CKRecordServer>.Context.self) private var context
    /// }
    /// ```
    public func database<Server: SyncableServer>(
        for types: [any Codable.Type],
        server: @autoclosure @escaping () -> Server,
        inMemory: Bool = false,
        onSetup: @escaping (Result<Database<Server>, DatabaseError>) -> Void = { _ in }
    ) -> some View {
        modifier(DatabaseModifier(types: types, server: server, inMemory: inMemory, onSetup: onSetup))
    }

    /// Opens a `LocalDatabase` for `types`, once, and puts its `mainContext` in the environment, as
    /// `database(for:server:inMemory:onSetup:)` describes.
    ///
    /// ```swift
    /// WindowGroup {
    ///     NoteList().database(for: [Folder.self, Note.self, Tag.self])
    /// }
    /// ```
    public func database(
        for types: [any Codable.Type],
        inMemory: Bool = false,
        onSetup: @escaping (Result<LocalDatabase, DatabaseError>) -> Void = { _ in }
    ) -> some View {
        database(for: types, server: Local(), inMemory: inMemory, onSetup: onSetup)
    }

    /// Puts `database.mainContext` in the environment, for a database the app opened itself, such as one it also syncs
    /// from a background task, as `modelContainer(_:)` does for SwiftData.
    ///
    /// ```swift
    /// NoteList().database(database)
    /// ```
    public func database<Server: SyncableServer>(_ database: Database<Server>) -> some View {
        environment(database.mainContext)
    }
}

/// Opens its database the first time its body runs and keeps it for as long as the view lives.
private struct DatabaseModifier<Server: SyncableServer>: ViewModifier {
    /// The database once opened, and how its opening went until `onSetup` hears it. A class, so the body can fill it
    /// without changing state while the view updates.
    final class Opened {
        var database: Database<Server>?
        var unreported: Result<Database<Server>, DatabaseError>?
    }

    let types: [any Codable.Type]
    let server: () -> Server
    let inMemory: Bool
    let onSetup: (Result<Database<Server>, DatabaseError>) -> Void
    /// Made once for the view's life: SwiftUI keeps the first and drops each later one, which costs nothing.
    @State private var opened = Opened()

    func body(content: Content) -> some View {
        content
            .environment(database.mainContext)
            // Reported after the update, so `onSetup` may change the app's own state, such as to show an alert.
            .onAppear {
                guard let result = opened.unreported else { return }
                opened.unreported = nil
                onSetup(result)
            }
    }

    /// The database, opened on the first call.
    private var database: Database<Server> {
        if let database = opened.database { return database }
        let server: Server = server()
        let database: Database<Server>
        do {
            database = try Database(for: types, server: server, file: inMemory ? nil : Database<Server>.defaultFile)
            opened.unreported = .success(database)
        } catch {
            // In memory, so the app keeps running: with `types` when only the file failed, else with none.
            database = (try? Database(for: types, server: server, file: nil)) ?? (try! Database(for: [], server: server, file: nil))
            opened.unreported = .failure(error)
        }
        opened.database = database
        return database
    }
}
#endif
