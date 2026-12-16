# Setting up a database

Open a database for your types, choose the server it syncs with, group values into zones, and learn how changes from
different devices merge.

## Overview

A `Database<Server>` is one SQLite file that holds every value of the types you register. The database owns the
file, the merging, the drafts and the queries. `Server` is the type that knows how to reach a service, and it decides
nothing else. `LocalDatabase`, which is `Database<Local>`, never syncs, so an app can be built against it first and
move the same file to a cloud server later without losing a value.

Three ideas carry through every guide:

- **A value is a struct.** Each one is stored as JSON under an address: its type's name, its `id` and its zone.
  [Modeling data](Models.md) covers what a type can hold.
- **A zone is a group of values** that a server keeps, shares and removes together, such as one person's private
  notes or a folder shared with a team.
- **Every change merges.** Each stored value remembers the last version the server confirmed, so an edit made on two
  devices, or in two windows, merges key by key rather than one copy replacing the other.

## Open the database in an app

The `database(for:)` modifier opens the database the first time a view or scene asks for it and puts its
`mainContext` in the environment, as SwiftData's `modelContainer(for:)` does:

```swift
@main struct NotesApp: App {
    var body: some Scene {
        WindowGroup { NoteList() }
            .database(for: [Folder.self, Note.self, Tag.self])
    }
}
```

The file is `Database.defaultFile`: `Database.sqlite` in a `Database` folder inside Application Support, under a folder
named for the app's bundle identifier. Every later call that names the same server and the same types shares the open
database, so SwiftUI can run the body as often as it likes, and every window shares one `mainContext`.
[Building views](SwiftUI.md) covers the views that read it.

`onSetup` hears how the open went, on the next turn of the main actor:

```swift
.database(for: [Folder.self, Note.self, Tag.self]) { result in
    if case .failure(let error) = result { print("The database did not open: \(error.localizedDescription)") }
}
```

> [!IMPORTANT]
> A database that fails to open is replaced by an in-memory one, so the views keep working, but nothing saved survives
> a relaunch. Show the failure to the user, in `onSetup` or in the first `onDatabaseError(perform:)` handler a view
> sets, which hears it too. The usual causes are a type the database refuses, described below, and asking for a file
> that is already open with another server or another list of types.

## Open the database yourself

Background work, command-line tools, tests and an app that keeps its file elsewhere open the database directly. A file
in an App Group container, for example, is opened by hand and handed to the views with `database(_:)`:

```swift
@main struct NotesApp: App {
    let database: LocalDatabase

    init() {
        let group: URL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.example.notes")!
        do {
            database = try LocalDatabase(for: [Folder.self, Note.self, Tag.self], file: group.appending(path: "Database.sqlite"))
        } catch {
            fatalError("The database did not open: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup { NoteList() }
            .database(database)
    }
}
```

`Database` is a `Sendable` class. Every call is synchronous except `start()` and `sync()`, and a `Mutex` gives one
caller at a time the connection, so one database can be shared across tasks and threads. `file: nil` keeps everything in
memory. Asset files live in a folder named `<file>.assets` beside the database file.

Open one `Database` per file in each process, and share it, such as through a `static let` the app owns, which a
widget's timeline provider or an App Intent in the same process reads too. A second instance on the same file has its
own observers, so a context on one never hears what the other commits until the app next becomes active.

> [!NOTE]
> Two processes, such as an app and its widget extension, may open one file, since SQLite locks it. Each process hears
> its own transactions at once. Each context checks for the other process's commits when it is made and whenever the
> app becomes active, and then every view reads again, so a widget's change shows when the user comes back.

## Register your types

Every type the database stores is named when it opens: each model, and each type stored under a key with
`@DataStorage`. The database describes each one with a `JSONSchema` and checks it. These throw `DatabaseError.schema`
as the database opens, rather than at the first save:

- Two types with one bare name, such as `Library.Item` and `Store.Item`. A type is stored under its bare name.
- A type named `Reference`, which is the name of the database's own reference rows.
- A type whose name begins `DataStorage_`, which is how values stored under a key are named.
- References that do not pair, such as a `from:` naming a property that does not point back.
- An `@Asset` below a type's top level.
- A property the database cannot describe, such as an enum that does not conform to `CaseIterable`, as [What a stored type can hold](Models.md#what-a-stored-type-can-hold) lists.
- A type the server refuses in `schema(for:)`, such as one whose name its service cannot use.

Inserting a value of a type the database was not opened with stops the app, at `context.insert(_:in:)` or as a batch's
transaction applies it, as SwiftData's `insert` does for a model not in its schema. So does a value that does not
encode as a JSON object, such as a type whose `encode(to:)` writes a single value. Neither could ever be stored, and
both fail the same way on every run, so the first run finds them.

> [!IMPORTANT]
> A type's bare name is part of every stored address. Renaming `Note` to `Memo` leaves every saved note under `Note`,
> where `Memo` never reads it. Renaming a property leaves the old key in each saved value and gives the new property its
> empty value, as [Add a property in a later version](Models.md#add-a-property-in-a-later-version) describes. Keep both
> names stable once a version ships.

### Keep models nonisolated

The database reads, decodes and edits values off the main actor, in transactions and syncing, so a model's `Codable`
and `Identifiable` conformances must not belong to the main actor. A plain `struct` has nonisolated conformances in a
target whose **Default Actor Isolation** build setting is `nonisolated`, the Swift package default. A new Xcode app
project sets it to `MainActor`, which makes every `struct` in the target `@MainActor`, and then `@References`,
`#Predicate` and `SortDescriptor` key paths refuse the model, even one declared `Sendable`. Either:

- Set the app target's Default Actor Isolation to `nonisolated`, or keep the models in their own module or package
  that uses it, so they stay plain structs. This is the cleaner choice.
- Write `nonisolated struct Note` on each model in a `MainActor` target.

## Choose a server

| Server | Syncs |
|---|---|
| `Local` | Never. `sync()` does nothing. |
| Your own `SyncableServer` | With any service: a REST API, a document store, another database. |
| `CKRecordServer`, from [swift-record](https://github.com/JonathanStorey/swift-record) | With the user's private and shared iCloud databases, through `CKSyncEngine`, each `Zone` a CloudKit record zone. |

Every server names zones with the same `Zone`, as [Group values into zones](#group-values-into-zones) describes.

The database's type names its server, so a typealias keeps every view short, as `LocalDatabase` does for `Local`:

```swift
typealias AppDatabase = Database<NotesServer>

WindowGroup { NoteList() }
    .database(for: [Folder.self, Note.self, Tag.self], server: NotesServer(baseURL: serviceURL))

struct NoteList: View {
    @Environment(AppDatabase.Context.self) private var context
}
```

[Building a server](Servers.md) covers writing your own.

## Start syncing

A database opened by `.database(for:server:)` syncs on its own. The server starts as the database opens, and the
database syncs as its `autosync` strategy says:

| `autosync:` | Syncs |
|---|---|
| `.whenIdle(for: .seconds(2))`, the default | Two seconds after the app's own saves pause, so a burst of saves syncs once. At once when the app leaves with a change waiting, or saves one while away, such as the context's autosave on the way out. As the app becomes active, launch included. |
| `.whenActive` | As the app becomes active, launch included. A change waits for the next activation. |
| `nil` | Only when the app calls `sync()`. A server that schedules its own work, such as one built on `CKSyncEngine`, needs only the start. |

```swift
WindowGroup { NoteList() }
    .database(for: [Note.self, Tag.self], server: MyServer(), autosync: .whenActive)
```

Only the app's own saves count, never what the server brought in. On iOS, iPadOS, tvOS, visionOS and watchOS each
automatic sync asks the system for background time, so one that starts as the app leaves can finish. A Mac app keeps
running when it leaves. A start or a sync that fails is logged, and the next change or activation tries again.

A database you open yourself starts with `autosync` set to `nil`. Set it, and call `start()`, when the app is ready:

```swift
database.autosync = .whenIdle(for: .seconds(5))
try await database.start()
```

Three calls sync by hand:

- **`database.start()`** starts the server once. A start that throws is tried again by the next call, or by the next
  sync, which starts the server first. Call it yourself when a failure, such as a signed-out account, must reach code
  that can act on it.
- **`database.sync()`** fetches the server's changes, then sends every change it has not confirmed. Fetching first
  means each upload carries the server's latest version. Overlapping calls share work: ten calls at once sync at most
  twice, and each returns once a sync that started after it was made has finished.
- **`context.refresh()`** syncs, then returns once the context shows what arrived, which is what `.refreshable` wants.

```swift
List { … }
    .refreshable { try? await context.refresh() }
```

> [!NOTE]
> Activation is the system's: on iOS, iPadOS, visionOS and tvOS when the app comes forward, and on macOS when it
> becomes the active app. Linux has none, so there only `.whenIdle`'s pause, or a call, syncs.

## Begin local, then add a server

A file belongs to no server, and `Database.defaultFile` is the same for every server. An app built on `Local` keeps
every value when a later version opens the same file with a cloud server:

```swift
// Version 1
.database(for: [Folder.self, Note.self, Tag.self])

// Version 2
.database(for: [Folder.self, Note.self, Tag.self], server: CKRecordServer(container: .default()))
```

As the file opens with a new server:

- **Values `Local` saved wait to be sent**, since they never synced. The first sync fetches everything the server
  holds, then sends everything local. A value the server already holds merges with the local one on the way in, so it
  is not uploaded twice.
- **The user's own zones are kept**, since every server names zones with the same `Zone`. `Local`'s `"work"` is the
  new server's `"work"`, and `Zone.default` is its default zone too.
- **Another server's tags and tokens are dropped** when the file last synced with a different server. Every value then
  waits to be sent again, and values in a zone shared from another account are deleted.

> [!NOTE]
> Values meet only by address. A note made on two devices while each was local, each with its own `UUID`, becomes two
> notes once both sync. A value that should exist once, such as a tag named "Work", needs an `id` both devices derive
> the same way, as [Choose an id](Models.md#choose-an-id) shows.

A value deleted while the file belonged to one server is not deleted on another, so switching back to an earlier
server brings it back at the first fetch.

## Group values into zones

Every value lives in a zone, a `Zone`, which is the same type for every server. An app names its own zones with a
string, and leaving a zone out means `Zone.default`, the zone named `"Default"`:

```swift
try database.transaction { $0.insert(note, in: "work") }
let work: Note? = try database.fetch(Note.self, id: note.id, in: "work")
try database.transaction { $0.delete(zone: "work") }   // every value in it, as deletions that sync
```

A zone name follows CloudKit's rules, the strictest of the services: 1 to 255 ASCII characters, not starting with
`_`. Names compare exactly, so `"Work"` and `"work"` are two zones. An invalid name is a mistake in the code and traps
with a message. `Zone.isValid(_:)` checks a name the user typed first.

A zone shared from another account also has an `owner`. Only the server makes such a zone, as it fetches one, so the
app reads it from the values it fetched or from the server's own type.

Every `Context` call takes `in:` too, and one context keeps drafts in every zone until `save()` or `rollback()`.
`@Records(in:)` and `@DataStorage(_:in:)` read the zone they name.

Zones follow two rules:

- **References never cross zones.** A reference lives in the zone of the value holding it, beside both of its values.
- **Deleting a zone deletes its values**, as deletions that sync. Removing the zone itself from the service, or sharing
  it, is a method on the server's own type.

## Understand how changes merge

Each stored value keeps the **base** it changed from, the last version the server confirmed, so every merge knows what
each side changed, as `git` does. A merge goes property by property: changes to different properties combine, and only
a property both sides changed needs a rule.

Two kinds of merge use that base. A **server merge** settles a local change against another device's, and where both
changed one property, the one saved later wins, or the local one when the server keeps no dates. A **draft merge**
settles an unsaved edit against a save made elsewhere while the context held it, and the draft always wins.

[How changes merge](Merging.md) explains both, shows what each kind of property does by default, and covers
`Mergeable` for types that know better.

## Keep older and newer versions working together

Devices update at different times, so a value saved by one version is read by others:

- **A key an older version never wrote** is filled as the value is read: `false`, `0`, `""`, `[]` or `[:]`, or the
  property type's own `JSONDefaultable.defaultValue`. A value with a missing key nothing fills is read as missing.
- **A key a newer version added** is kept through every save, as above.
- **A type a newer version added** reaches an older one as a type it does not know. The server keeps syncing it as
  plain JSON, and no query of the older app reads it.

[Add a property in a later version](Models.md#add-a-property-in-a-later-version) shows which properties need a
default.

## Catch mistakes while you build

The database sorts what goes wrong by who can fix it:

| What went wrong | What happens |
|---|---|
| A mistake that would lose data, such as inserting a type not registered | Stops the app with a precondition failure, at the line that made it. |
| A mistake the app survives, such as a predicate SQLite cannot run in `@Records` or an `@Asset` set to a URL that is not a file | An Xcode runtime warning in a debug build, purple in the issue navigator, as SwiftUI reports its own misuse. The view shows no values or the default. |
| A value this version cannot read, such as after a property's type changed | A runtime warning in a debug build, since it means a change older or newer versions cannot take. The value reads as missing, and the keys it cannot read are kept as they were. |
| Something outside the code, such as a full disk or no network | Logged. The next save, or the next sync, throws it or tries again. |

Release builds only log, so a shipped app never shows any of it.

## Test with an in-memory database

`file: nil` keeps a database in memory, and the SwiftUI modifiers take `inMemory: true`, so a test or a preview never
touches the app's file:

```swift
@Test func archivingHidesANote() throws {
    let database = try LocalDatabase(for: Note.self, file: nil)
    try database.transaction { $0.insert(Note(title: "Groceries", isArchived: true)) }
    #expect(try database.fetchCount(Note.self, where: #Predicate { !$0.isArchived }) == 0)
}
```

Two databases syncing through `TestServer`, from the `SwiftDatabaseTesting` library, behave as two devices, which is how
the package tests merging. [Testing a server](Servers.md#testing-a-server) describes it.
