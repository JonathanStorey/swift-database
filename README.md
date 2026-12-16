# swift-database

Store plain Swift structs in SQLite, edit them as drafts, and sync them through any server, with changes from every
device merged property by property.

## Overview

swift-database gives an app SwiftData's shape without SwiftData's objects. A context inserts, deletes, saves and rolls
back. Queries take `#Predicate` and `SortDescriptor`. `@Records` fills a list as `@Query` does. The values are plain
`Codable` structs, and the database underneath is one SQLite file that any server can sync.

- **Values, not objects.** A model is a `Codable`, `Identifiable` struct. An edit is a copy until the context gets it
  back, a value crosses threads freely, and what you declare is exactly what is stored and synced.
- **Local first.** A file belongs to no server, so an app built on `LocalDatabase` keeps every value when it later
  syncs with CloudKit or a service of its own.
- **Every change merges.** Each value remembers the version its changes started from, so edits from two devices, or
  two windows, merge key by key. A property's type can bring its own rules, such as a counter that adds both sides.
- **Exact queries.** SQLite answers exactly what Swift would give by filtering and sorting every value, text included.
  A predicate SQLite cannot run throws, rather than quietly reading every value.
- **Built for Swift 6.** The database is `Sendable`, the context is `@MainActor` and `@Observable`, errors are typed,
  and views refresh only for what they read.

## Installation

```swift
.package(url: "https://github.com/JonathanStorey/swift-database", branch: "main"),
```

```swift
.product(name: "SwiftDatabase", package: "swift-database"),
```

`import SwiftDatabase` is the only import an app needs. It re-exports Versioning, home of `Mergeable`,
`JSONDefaultable` and the JSON types the API is built on.

A test target can add `.product(name: "SwiftDatabaseTesting", package: "swift-database")` for `TestServer`, an
in-memory cloud for two-device tests, and the sync scenarios every server should pass, as
[Building a server](Documentation/Servers.md#testing-a-server) describes.

## Quick start

```swift
import SwiftDatabase
import SwiftUI

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    var isArchived: Bool = false
}

@main struct NotesApp: App {
    var body: some Scene {
        WindowGroup { NoteList() }
            .database(for: [Note.self])   // opens the database and puts its context in the environment
    }
}

struct NoteList: View {
    @Records(where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)]) private var notes: [Note]
    @State private var editing: Note?

    var body: some View {
        List(notes) { note in
            Button(note.title) { editing = note }
        }
        .toolbar { Button("New Note") { editing = Note() } }
        .sheet(item: $editing) { NoteEditor(note: $0) }
    }
}

struct NoteEditor: View {
    @Environment(LocalDatabase.Context.self) private var context
    @Environment(\.dismiss) private var dismiss
    @State var note: Note

    var body: some View {
        Form { TextField("Title", text: $note.title) }
            .toolbar {
                Button("Save") { context.insert(note); dismiss() }
                Button("Cancel", role: .cancel) { dismiss() }   // the edit was only ever a copy
            }
    }
}
```

`insert` makes a draft that every view reading the context shows at once. The context saves its drafts in one
transaction when the app calls `save()`, and on its own as the app stops being active, so nothing is lost to the app
switcher.

## Guides

| Guide | Covers |
|---|---|
| [Setting up a database](Documentation/Setup.md) | Opening the database, choosing a server, starting to sync, moving from local to a server, and zones. |
| [Modeling data](Documentation/Models.md) | Why structs, what a type can hold, ids, versions, custom merges, `@Asset`, `@Indexed`, references and relationships. |
| [How changes merge](Documentation/Merging.md) | Server and draft three-way merges, what each kind of property does by default, and `Mergeable`. |
| [Working with a context](Documentation/Context.md) | Editing, saving, queries, deletes, undo, autosave, following changes, and writing from the background. |
| [Building views](Documentation/SwiftUI.md) | `@Records`, `@Record`, `@References`, `@Reference` and `@DataStorage`, editors with Cancel, detail views, previews, and how views stay current. |
| [Building a server](Documentation/Servers.md) | The `SyncableServer` protocol, the session, tokens, zones, references, validating the round trip, testing with `SwiftDatabaseTesting`, and what needs special care. |
| [Database scenarios](Documentation/Scenarios.md) | Edge cases and highlights of the database, the context, the wrappers and a server's session, each with the path it takes, its tests, a grade, and the recommendations that follow. |

## Concepts

| Term | Meaning |
|---|---|
| Database | One SQLite file holding every value of the registered types. `Database<Server>` syncs with `Server`, and `LocalDatabase` never syncs. |
| Context | Where the app edits, as SwiftData's `ModelContext`. It holds drafts until `save()` or `rollback()`. |
| Draft | An unsaved change in a context, which every read through that context already shows. |
| Zone | A group of values a server keeps, shares and removes together. Every value lives in one. |
| Reference | One value referring to another, declared with `@Reference` or `@References` and stored on its own. A two-sided reference is a relationship. |
| Base | The last version of a value the server confirmed, which every merge measures changes from. |
| Server | A `SyncableServer`: the type that moves values between the database and a service. |
| Snapshot | One stored value as a server sees it: its address, its JSON and the server's tag. |

## Coming from SwiftData

`insert`, `delete`, `save`, `rollback`, `hasChanges`, `undoManager`, `mainContext` and the delete rules
`.nullify` and `.cascade` mean what they mean in SwiftData. These differ:

| SwiftData | swift-database |
|---|---|
| `@Model final class Note` | `struct Note: Codable, Identifiable` |
| `.modelContainer(for: [Note.self])` | `.database(for: [Note.self])` |
| `@Environment(\.modelContext)` | `@Environment(LocalDatabase.Context.self)`, or your server's database type |
| `.modelContext(editor)` | `.databaseContext(editor)` |
| `@Query(filter:sort:)` | `@Records(where:sortBy:batchSize:)` |
| `note.title = "New"` on a model | `note.title = "New"`, then `context.insert(note)` |
| `@Bindable var note` | `ForEach($notes) { $note in … }`, and a `Binding<Note>` in a detail view |
| `@Attribute(.unique)` | an `id` derived from the value, or `@DataStorage` for one value per app or zone |
| `@AppStorage("key")` beside the store | `@DataStorage("key")`, stored, synced and merged with everything else |
| `context.fetch(FetchDescriptor(predicate:sortBy:))` | `context.fetch(Note.self, where:sortBy:offset:limit:)` |
| `context.fetchCount(_:)` | `context.fetchCount(_:where:)` |
| `context.delete(model:where:)` | `context.delete(Note.self, where:)`, or `context.delete(zone:)` for a whole zone |
| `.modelContainer(for:isUndoEnabled: true)` | `.databaseUndo()` |
| an autosave that fails silently | `.onDatabaseError { error in … }`, for autosave, autosync and wrapper writes |
| `isAutosaveEnabled` | `context.autosave`: `.whenInactive` for `mainContext`, `nil` for a context you make, or `.whenIdle(for:)` |
| `@Relationship(deleteRule:inverse:)` | `@Reference` or `@References(deleteRule:)`, answered with `from:` |
| `.deny` | check `context.fetchCount(folder.notes) == 0` before deleting, or `.deleteOrphans` for targets others may share |
| `note.folder = folder` | `try context.insert(folder, into: note.folder)` |
| `note.folder?.name` | `try context.fetch(note.folder)?.name`, or `$0.folder?.name` in a predicate |
| `ForEach(note.tags)` in a view | `@References var tags: [Tag]`, set to `note.$tags` |
| `@Attribute(.externalStorage)` | `@Asset` |
| `@Transient var cache` | a computed property, or `@State` in the view |
| `@Bindable var note: Note` in a detail view | `@Record var note: Note`, which reads the newest by id and drafts edits |
| `#Index<Note>([\.title])` | `@Indexed var title: String` |
| `@ModelActor` | the `Sendable` database, from any task |
| `ModelContext.didSave` | `database.observe(_:)` |
| `VersionedSchema` | `JSONDefaultable` and optionals for properties added since |

## Requirements

- Swift 6.3 or later (Xcode 26.4 or later)
- macOS 15.4, iOS 18.4, tvOS 18.4, watchOS 11.4 or visionOS 2.4 or later, or Linux with `libsqlite3-dev`
- Models in a target whose Default Actor Isolation is `nonisolated`, or declared `nonisolated struct`, as
  [Keep models nonisolated](Documentation/Setup.md#keep-models-nonisolated) explains

CloudKit syncing lives in its own package, [swift-record](https://github.com/JonathanStorey/swift-record).
