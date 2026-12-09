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
> a relaunch. Handle the failure in `onSetup`. The usual causes are a type the database refuses, described below, and
> asking for a file that is already open with another server or another list of types.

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

> [!NOTE]
> Two processes, such as an app and its widget, may open one file, since SQLite locks it. Each process hears only its
> own transactions, though, so a view in one does not refresh for a change the other made until it reads again.

## Register your types

Every type the database stores is named when it opens: each model, and each type stored under a key with
`@DataStorage`. The database describes each one with a `JSONSchema` and checks it. These throw `DatabaseError.schema`
as the database opens, rather than at the first save:

- Two types with one bare name, such as `Library.Item` and `Store.Item`. A type is stored under its bare name.
- A type named `Reference`, which is the name of the database's own reference rows.
- A type whose name begins `DataStorage_`, which is how values stored under a key are named.
- References that do not pair, such as a `from:` naming a property that does not point back.
- An `@Asset` below a type's top level.
- A property the database cannot describe, such as an enum with associated values that does not conform to
  `JSONDefaultable`, as [What a stored type can hold](Models.md#what-a-stored-type-can-hold) lists.
- A type the server refuses in `schema(for:)`, such as one whose name its service cannot use.

> [!IMPORTANT]
> A type's bare name is part of every stored address. Renaming `Note` to `Memo` leaves every saved note under `Note`,
> where `Memo` never reads it. Renaming a property leaves the old key in each saved value and gives the new property its
> empty value, as [Add a property in a later version](Models.md#add-a-property-in-a-later-version) describes. Keep both
> names stable once a version ships.

## Choose a server

| Server | Syncs | Zones |
|---|---|---|
| `Local` | Never. `sync()` does nothing. | `String`, with `"Default"` as the default zone. |
| Your own `SyncableServer` | With any service: a REST API, a document store, another database. | Whatever its `Zone` type names. |
| `CKRecordServer`, from [swift-record](https://github.com/JonathanStorey/swift-record) | With the user's private and shared iCloud databases, through `CKSyncEngine`. | CloudKit record zones, with their owners. |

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
- **Zones that encode as a plain string are kept**, such as `Local`'s `"work"`, when the new server's own zones encode
  the same way. Values with no zone move to the server's `defaultZone` when its `Zone` cannot be `nil`, as `Local`'s
  cannot. A server that names its own default zone `"Default"`, as `Local` does, keeps them in its default zone too.
- **Another server's tags and tokens are dropped** when the file last synced with a different server. Every value then
  waits to be sent again, and values in a zone the new server cannot name, such as one shared from another account,
  are deleted.

> [!NOTE]
> Values meet only by address. A note made on two devices while each was local, each with its own `UUID`, becomes two
> notes once both sync. A value that should exist once, such as a tag named "Work", needs an `id` both devices derive
> the same way, as [Choose an id](Models.md#choose-an-id) shows.

A value deleted while the file belonged to one server is not deleted on another, so switching back to an earlier
server brings it back at the first fetch.

## Group values into zones

Every value lives in a zone. The server's `Zone` type decides how an app names one:

- **`DefaultZone`** means a server without zones. Its only case is `.default`, the server's default zone.
- **Any other zone**, such as `Local`'s `String` or a struct holding a CloudKit zone and its owner, names its default
  with the server's `static var defaultZone`. `Local`'s is `"Default"`.

Every database call takes `in zone:`, and leaving it out means the default zone:

```swift
try database.transaction { $0.insert(note, in: "work") }
let work: Note? = try database.fetch(Note.self, id: note.id, in: "work")
try database.transaction { $0.delete(zone: "work") }   // every value in it, as deletions that sync
```

A context works in one zone at a time, its `zone`, which starts as the server's default. Setting it moves every read
and every change, and keeps the drafts of every zone until `save()` or `rollback()`. `@Records(in:)` and
`@DataStorage(_:in:)` read one zone whatever the context's is.

Zones follow three rules:

- **References never cross zones.** A reference lives in the zone of the value holding it, beside both of its values.
- **Deleting a zone deletes its values**, as deletions that sync. Removing the zone itself from the service, or sharing
  it, is a method on the server's own type.
- **A zone's encoding is permanent.** Each stored address holds the zone as JSON, so a `Zone` type that later encodes
  differently orphans every value stored under the old text.

## Understand how changes merge

Each stored value keeps three things: its current JSON, the **base** it changed from, which is the last version the
server confirmed, and the server's **tag** for that base. Because the base is kept, a merge always knows what each side
changed, as `git` does.

Merges happen in three places:

- **When the server sends a value** that also has unsent local changes, the server's version becomes the new base, and
  the local changes merge on top.
- **When a context saves**, each draft merges onto whatever was saved since the draft opened, such as a value that
  synced while the user typed. The draft wins where both changed one key.
- **While a context holds drafts**, a value saved elsewhere is merged into each draft at once, so an untouched draft
  shows the new value and an edited one keeps its edit.

A merge goes key by key, at every depth:

| Both sides changed | The merge |
|---|---|
| Different keys, such as `title` here and `isArchived` there | Keeps both changes. |
| One key, of a type that conforms to `Mergeable` | Merges it by the type's own rules, such as a counter that adds both increments. |
| An array of `Identifiable` elements | Merges element by element, matched by `id`. |
| A dictionary | Merges value by value, matched by key. |
| One key, any other way | Keeps the side the server's `mergeStrategy` names. |
| A value, which one side deleted | Deletes it. A deletion wins over an edit from either side. |

`mergeStrategy` is `.ours` unless the server says otherwise: the device that has not yet sent its change keeps it and
sends it, so the device that syncs last wins. `.theirs` keeps the server's version, so the change that reached the
server first wins.

> [!NOTE]
> The one exception to "a deletion wins" is an edit still unsaved in a context. When another device deletes a value
> that a context holds a draft of, the draft is kept, and saving it brings the value back as new.

A type, or a type used by one of its properties, takes its own rules by conforming to `Mergeable`, as
[Merge a property your own way](Models.md#merge-a-property-your-own-way) shows. A type that declares nothing merges
key by key as above.

A merge never throws. What it cannot settle, it handles and logs:

- A key the registered type cannot read, such as another app version's change of type or an enum case this version
  does not know, keeps the server's value, so an app never uploads its own shape over another version's data.
- A top-level key the registered type does not declare, such as a newer version's property, is kept when the app saves
  the value, so an older version never removes a newer version's data.
- A body that is not a JSON object is ignored.

## Keep older and newer versions working together

Devices update at different times, so a value saved by one version is read by others:

- **A key an older version never wrote** is filled as the value is read: `false`, `0`, `""`, `[]` or `[:]`, or the
  property type's own `JSONDefaultable.defaultValue`. A value with a missing key nothing fills is read as missing.
- **A key a newer version added** is kept through every save, as above.
- **A type a newer version added** reaches an older one as a type it does not know. The server keeps syncing it as
  plain JSON, and no query of the older app reads it.

[Add a property in a later version](Models.md#add-a-property-in-a-later-version) shows which properties need a
default.

## Test with an in-memory database

`file: nil` keeps a database in memory, and the SwiftUI modifiers take `inMemory: true`, so a test or a preview never
touches the app's file:

```swift
@Test func archivingHidesANote() throws {
    let database = try LocalDatabase(for: Note.self, file: nil)
    try database.transaction { $0.insert(Note(title: "Groceries", isArchived: true)) }
    #expect(try database.count(Note.self, where: #Predicate { !$0.isArchived }) == 0)
}
```

Two databases syncing through one fake server that keeps its entities in memory behave as two devices, which is how
the package tests merging. [Testing a server](Servers.md#testing-a-server) describes it.
