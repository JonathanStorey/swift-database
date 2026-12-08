# swift-database

An easy-to-use SQLite wrapper for storing Swift structs, built for Swift 6 strict concurrency. Its app-facing API
mirrors SwiftData: a context with `insert`, `delete`, `fetch`, `save` and `rollback`, queries with `#Predicate` and
`SortDescriptor`, a SwiftUI modifier that opens the database, and references with delete rules. Values are plain
`Codable` structs, and a database syncs through any server that conforms to `SyncableServer`.

## Installation

```swift
.package(url: "https://github.com/JonathanStorey/swift-database", branch: "main")
```

```swift
.product(name: "SwiftDatabase", package: "swift-database"),
```

`import SwiftDatabase` is the only import an app needs. It re-exports Versioning, home of `JSONDefaultable`,
`Mergeable`, `JSONFilter` and the JSON types the API is built on.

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
        // Opens the database once and puts its mainContext in the environment, as SwiftData's modelContainer(for:).
        WindowGroup { NoteList() }
            .database(for: [Note.self])
    }
}

struct NoteList: View {
    @Environment(LocalDatabase.Context.self) private var context
    @State private var editing: Note?

    var body: some View {
        let notes: [Note] = (try? context.fetch(Note.self, where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)])) ?? []
        List(notes) { note in
            Button(note.title) { editing = note }
        }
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
                Button("Save") { context.insert(note); try? context.save(); dismiss() }
                Button("Cancel", role: .cancel) { dismiss() }   // the edit was only ever a copy
            }
    }
}
```

A value is a struct, so an edit is a copy until `insert` hands it back to the context, and Cancel has nothing to undo.
`insert` makes a draft that every view reading the context sees at once, `save()` writes every draft in one
transaction, and `rollback()` drops them. The `mainContext` also saves on its own as the app stops being active, so no
draft is lost to the app switcher.

## Coming from SwiftData

`insert`, `delete`, `save`, `rollback`, `hasChanges`, `undoManager`, `mainContext`, `@Transient` and the delete rules
`.nullify` and `.cascade` mean what they mean in SwiftData. These differ:

| SwiftData | SwiftDatabase |
|---|---|
| `@Model final class Note` | `struct Note: Codable, Identifiable` |
| `.modelContainer(for: [Note.self])` | `.database(for: [Note.self])` |
| `@Environment(\.modelContext)` | `@Environment(LocalDatabase.Context.self)`, or your server's database type |
| `@Query(filter:sort:)` | `@Records(where:sortBy:batchSize:)` |
| `#Index<Note>([\.title])` | `extension Note: Indexed { static var indexes: [[PartialKeyPath<Note>]] { [[\.title]] } }` |
| `@AppStorage("key")` beside the store | `@DataStorage("key")`, stored and synced with everything else |
| `context.fetch(FetchDescriptor(predicate:sortBy:))` | `context.fetch(Note.self, where:sortBy:offset:limit:)` |
| `context.fetchCount(_:)` | `context.count(_:where:)` |
| `context.delete(model:where:)` | `context.delete(Note.self, where:)`, or `context.delete(zone:)` for a whole zone |
| `.modelContainer(for:isUndoEnabled: true)` | `context.undoManager = undoManager`, from `@Environment(\.undoManager)` |
| `note.title = "New"` on a model | `note.title = "New"`, then `context.insert(note)` |
| `isAutosaveEnabled` | `context.autosave`: `.whenInactive` for `mainContext`, `nil` for a context you make, or `.whenIdle(for:)` |
| `@Relationship(deleteRule:inverse:)` | `@Reference` or `@References(deleteRule:)`, answered with `from:` |
| `.deny` | check `folder.notes.isEmpty` before deleting, or `.deleteOrphans` for targets others may share |
| `note.folder = folder` | `try context.insert(note, into: folder, at: \.notes)` |
| `note.folder?.name` | `try context.fetch(note.folder)?.name` |
| `ForEach(note.tags)` in a view | `@Referenced var tags: [Tag]`, set to `Referenced(note.tags)` |
| `@Bindable var note` in a row | `ForEach($notes) { $note in … }`, each edit a draft |
| `@Attribute(.externalStorage)` | `@Asset` |
| `@ModelActor` | the `Sendable` database, from any task |
| `ModelContext.didSave` | `database.observe(_:)` |
| `VersionedSchema` | `JSONDefaultable` for properties added since |

## Declaring types

Any `Codable` struct that is `Identifiable` with a `Codable` id is a type the database stores. A database registers its
types as it opens, as a `ModelContainer` does.

### References and relationships

`@Reference` holds one reference and `@References` many. A reference is one-sided unless a property on its target
answers it with `from:`. A two-sided reference is a relationship, and the two shapes decide its kind: one-to-one,
one-to-many or many-to-many. A one-sided reference's target knows nothing of it. The macro keeps each reference in
private storage with a default value, so the memberwise initializer still works and leaves the references out. A type
holding either is `Sendable`, as a struct of `Sendable` values is without saying so, since its references carry a copy
of it.

```swift
struct Folder: Codable, Identifiable {
    var id: UUID
    var name: String
    @References(to: Note.self, deleteRule: .cascade) var notes: References<Note>
}

struct Note: Codable, Identifiable {
    var id: UUID
    var title: String
    var isArchived: Bool
    @Reference(from: \Folder.notes) var folder: Reference<Folder>   // answers Folder.notes: one-to-many
    @References var tags: References<Tag>                           // one-sided
}
```

A `Reference` holds its target's id or none. `References` is a list of one `Reference` to each target, in the order
they were added, so a view can hand a row one tag's reference, as below:

```swift
note.folder.id                          // Folder.ID?, nil when the note is in no folder
note.folder == nil                      // true when it is in none
note.tags.map(\.id)                     // [Tag.ID?], each one set
note.tags.contains { $0.id == tagID }   // whether the note has that tag
ForEach(note.tags) { TagRow(tag: $0) }  // each row given a Reference<Tag>
```

`nil` is the empty `Reference`, as it is the empty `Optional`. Two places keep their own `nil`. Through optional
chaining, `try context.fetch(Note.self, id: id)?.folder == nil` asks whether the note is missing, so ask
`?.folder.isEmpty == true` instead. In a `Predicate`, whose `nil` is always an `Optional`, test `$0.folder.isEmpty` or
`$0.folder.id == nil`.

Each reference is stored as a value of its own, of type `Reference`, which syncs and merges like any other, so a
property is read-only and never in its holder's JSON. Every fetch fills it from the saved references, in the order they
were made, and a predicate may test it, as the `count` under [Queries](#queries) does. A context or a batch adds and
removes references.

`deleteRule` says what deleting the holder does to its targets:

| Rule | Deleting the holder |
|---|---|
| `.nullify`, the default | deletes its references, and the targets stay. |
| `.cascade` | deletes its targets too, each by its own rules. Only a reference whose answer holds one can cascade, such as `Folder.notes` answered by `Note.folder`, so each target belongs to this holder alone. |
| `.deleteOrphans` | deletes each target nothing else still refers to, as Hibernate's `orphanRemoval` does, such as a tag no other note holds. Any reference can have it. |

A relationship counts from either side, so a tag stays while any note holds it. A one-sided reference counts only for
its target, so a value's own one-sided references never keep it. `remove(_:from:at:)` never deletes a target, whatever
the rule.

A reference's place in a list is when it was made, so removing one and adding it again moves it to the end, and the
move syncs as one edit. When two devices change the same reference, the later place wins. When two devices each set a
`@Reference`, such as moving one note to different folders, the later one wins on every device, and the database
deletes the other.

A fetch takes a reference too, and reads its targets from the zone of the value holding it, since references never
cross zones:

```swift
let folder: Folder? = try database.fetch(note.folder)   // nil when there is none
let tags: [Tag] = try database.fetch(note.tags)         // in the order they were added, leaving out any deleted
```

### Assets

```swift
struct Drawing: RawRepresentable, Mergeable {
    var rawValue: Data
    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing { … }
}

struct Note: Codable, Identifiable {
    var id: UUID
    @Asset var attachment: Data? = nil
    @Asset var drawing: Drawing? = nil
}

note.attachment = bytes      // writes the bytes to a temporary file
note.$attachment = fileURL   // or points at a file you own
```

`@Asset` keeps a file beside the value rather than inside its JSON, as `@Attribute(.externalStorage)` does in
SwiftData. The property reads as `Data`, or as your own `RawRepresentable` type whose raw value is `Data`, and its
projected value is the file's URL. Reading maps the file into memory, so its bytes are paged in only as they are used,
and a missing file reads as `nil`. Setting the value writes a temporary file named for its bytes, and saving copies it
into `<file>.assets` beside the database, where a file no value names any more is deleted as the database opens.

Only a top-level property can be an asset, since a server sends each one as a file of its own. Two assets are equal
when they name the same file. When both sides of a merge changed an asset, a `Mergeable` value merges the bytes, and any
other two different files conflict.

### Transient values

```swift
struct Note: Codable, Identifiable {
    var id: UUID
    var body: String
    @Transient var thumbnail: Image? = nil
}
```

`@Transient` keeps a value only in memory, such as a cache, as it does in SwiftData. It is never encoded, so it never
reaches the database or a server, and it is `nil` after every fetch, which is why the property is always optional. Its
value need not be `Codable`, `Hashable` or `Sendable`, and it takes no part in equality or hashing.

### Older values

A value saved by an older version lacks the keys of properties added since. `fetch` fills each one with an empty
value: `false`, `0`, `""`, `[]` or `[:]`. A property type that conforms to `JSONDefaultable` supplies its own default,
which suits an enum or a struct:

```swift
enum Priority: String, Codable, JSONDefaultable {
    case low, high
    static var defaultValue: Priority { .low }
}
```

A value with a missing key that nothing fills is fetched as missing. Only a missing key is filled: a key holding
another type, a required `null` and an unknown enum case still fail, since a newer version wrote them.

## The context

A `Database.Context` is where the app edits, as `ModelContext` is in SwiftData. It is `@MainActor` and `@Observable`:
each change is a draft that every view reading it sees at once, until `save()` writes every draft in one transaction or
`rollback()` drops them. Background work keeps using the `Sendable` database.

A view refreshes only for what it read, as `NSFetchedResultsController` tells an insert or delete apart from an update.
A view showing one note hears only that note. A list hears notes coming and going, an edit to a property its predicate
or sort reads, and an edit to a note it shows, and a property's references are heard apart from every other value's.
So editing a note in a sheet refreshes the sheet and that note's row, not every list behind it. `hasChanges` hears
every draft and save, and a transaction the database commits refreshes each value it names and each list of its types.

Views share the database's `mainContext`, made on first use, as `ModelContainer.mainContext` is. A context works in one
zone, its `zone`, which starts as the server's `defaultZone` and which the app sets, such as when a view moves to a
shared zone. Its drafts in every zone stay until `save()` or `rollback()`. `Context(database, zone: "work")` makes
another context, for drafts kept apart from the main one.

A context saves only when the app calls `save()`, except as its `autosave` says. The `mainContext` saves
`.whenInactive`: as the app stops being active, such as when a window loses focus or the app switcher opens on iOS and
iPadOS, or when another app becomes active or the app quits on macOS. A context the app makes, such as one for an
editor with a Cancel button, never saves on its own unless asked. That is quieter than SwiftData, which saves soon after
each change, because every save here is a transaction a server sends. `.whenIdle(for:)` also saves after a pause in
editing, and `nil` turns autosave off.

```swift
context.autosave = .whenIdle(for: .seconds(5))   // after five quiet seconds, and as the app stops being active

WindowGroup { NoteList() }
    .database(for: [Note.self], autosave: nil)    // the mainContext saves only when the app calls save()
```

`save()` and `rollback()` cancel a pending autosave. An autosave that fails keeps every draft and logs the error, and
the next one tries again, so an app that must hear a failure calls `save()` itself. The context reads the system's own
notifications rather than `scenePhase`, which misses the iOS app switcher and every case on macOS. Elsewhere, such as
on Linux, `.whenInactive` never fires and `.whenIdle(for:)` saves only after the pause.

On Apple platforms, `.database(for:)` opens the database once and puts its `mainContext` in the environment, as
SwiftData's `modelContainer(for:)` does; `.database(for:server:)` does the same for a server, and `.database(_:)` takes
one the app opened itself. Each works on a `View` or a `Scene`, and every call asking for the same server, types and
file shares one database, so no file ever has two servers syncing it; asking for an open file with another server
fails. A database that fails to open is replaced by an in-memory one, so the views keep working, and `onSetup` hears
why.

With a server, the environment holds `Database<Server>.Context`. A typealias keeps every view short, as `LocalDatabase`
does for `Local`:

```swift
typealias AppDatabase = Database<CKRecordServer>

struct NoteList: View {
    @Environment(AppDatabase.Context.self) private var context
}
```

References are added and removed from either side of a relationship, and kept to its kind: moving a note into a
folder takes it out of the old one.

```swift
try context.insert(note, into: folder, at: \.notes)   // or: try context.insert(folder, into: note, at: \.folder)
try context.insert(tag, into: note, at: \.tags)        // a new tag is inserted with the reference
try context.remove(tag, from: note, at: \.tags)        // both values stay
try context.delete(folder)                             // and its notes, which cascade, and every reference of each
```

A value either side names that the context has none of, being new or deleted here or elsewhere, is inserted as given,
so adding a tag to a note another device deleted brings the note back. A reference is written in the zone its value
was fetched from, since references never cross zones.

A view showing one value's references reads them with `@Referenced`, live from the context, so a tag added anywhere
shows at once. A `@References` property carries all it takes to read and change it on its own, the value
holding it included, so `Referenced(note.tags)` needs nothing else and a view can be handed `note.tags` alone. A
`@Reference` does the same, even holding nothing, so `Referenced(note.folder)` needs nothing else either. A list reads
as an array, and `$tags` is a `References<Tag>.Collection` of the tags themselves, as `$notes` is a
`Records<Note>.Collection`, whose `append` and `remove(atOffsets:)` go through the context and fit `onDelete`. A
`@Reference` reads as an optional, and `$folder` is a `Binding` with no operations: setting a folder replaces the old one, and `nil` removes it. Either way a change is the difference between the old
value and the new, as Versioning's `DiffableByElement` measures it, and the context applies it as drafts. A
reference's place is when it was added, which one timestamp orders on both sides of a many-to-many relationship, so a
list has no `move`, and each tag it gains is added last. Each read takes three statements however many tags there
are.

`ForEach($tags) { $tag in … }` and `ForEach($notes) { $note in … }` hand each row a `Binding` that edits its value as a
draft, so typing in one row refreshes that row alone. A row given one element of `note.tags` reads it with
`Referenced(tag)`, whose `Binding` edits that tag, points the reference at another tag when set to one, and removes it
when set to `nil`. `@Records` and `@Referenced` keep what they read and, when only a value they show changed, read that
value again rather than the list.

```swift
struct NoteDetail: View {
    @Referenced private var tags: [Tag]
    @Referenced private var folder: Folder?

    init(note: Note) {
        _tags = Referenced(note.tags)
        _folder = Referenced(note.folder)
    }

    var body: some View {
        List {
            ForEach($tags) { $tag in TextField("Name", text: $tag.name) }
                .onDelete { try? $tags.remove(atOffsets: $0) }
        }
        Picker("Folder", selection: $folder) { … }
    }
}

struct TagRow: View {
    @Referenced private var tag: Tag?

    init(tag: Reference<Tag>) { _tag = Referenced(tag) }

    var body: some View { Text(tag?.name ?? "") }
}
```

`delete(_:where:)` deletes each value a predicate accepts, or every value of a type, each by its rules, as SwiftData's
`delete(model:where:)` does, and `delete(zone:)` deletes everything in a zone, as `Batch.delete(zone:)` does. Both are
drafts like any other change, so reads leave the values out until `save()`, and `rollback()` brings them back. A value
another device adds to the zone before the save stays.

```swift
try context.delete(Note.self, where: #Predicate { $0.isArchived })
try context.delete(zone: sharedZone)
```

`delete` finds everything its rules reach before changing anything, against the context's drafts. A context follows
its database: a draft nobody edited takes what another device saved, an edit is merged onto it as `save()` would merge
it, and a drafted reference to a value deleted elsewhere is dropped. Its queries lay its drafts over the database's
answer.

`refresh()` syncs and returns once the context shows what arrived, so `.refreshable` stops its spinner at the right
moment, and `refresh(note)` reads a value you are holding as the context has it now. Neither saves nor drops a draft.

```swift
List(notes) { … }
    .refreshable { try? await context.refresh() }
```

`failure(of:)` reads why the server last refused a value until the app changes it, such as a record too large, as the
server's own `Failure` type, which is an `Error`. A draft keeps it, the next save clears it, and a view reading it
refreshes when the server saves or clears one. A `LocalDatabase` refuses nothing, so its `Failure` is `Never`.

```swift
if let failure = try context.failure(of: note) { throw failure }
```

### Undo

On Apple platforms, a context records each change with its `undoManager`, as `ModelContext` does, usually the
window's, which the Edit menu and shake to undo already drive:

```swift
struct NoteList: View {
    @Environment(\.undoManager) private var undoManager
    @Environment(LocalDatabase.Context.self) private var context

    var body: some View {
        List { … }
            .onChange(of: undoManager, initial: true) { context.undoManager = undoManager }
    }
}
```

The manager groups the changes of one event, such as a button's action, so one undo takes back a whole `delete` with
everything its rules reached, or a whole `delete(zone:)`. Undoing puts back what each change replaced, merged onto
whatever changed since, so a key another device saved in the meantime keeps that change. Undo after `save()` is a
change of its own, which the next save writes, as in Core Data, and `rollback()` forgets everything the context could
undo. A value `@DataStorage` stores saves at once and is never undone, as `@AppStorage`'s isn't.

### Stored values

A value stored under a key, such as the app's preferences, is read and written with `@DataStorage`, as `@AppStorage`
keeps one in `UserDefaults`, and syncs like every other value:

```swift
struct Preferences: Codable {
    var isCompact: Bool = false
    var sortOrder: SortOrder = .title
}

struct SettingsView: View {
    @DataStorage("preferences") private var preferences = Preferences()
    @DataStorage("team", in: sharedZone) private var team = Preferences()

    var body: some View {
        Toggle("Compact rows", isOn: $preferences.isCompact)
    }
}
```

Its type is registered with the rest, in `.database(for: [Note.self, Preferences.self])`, and any registered type can be
stored under a key. A stored value is a row like any other, named `DataStorage_Preferences` with the key as its id, so
no query of `Preferences` and no `@Records` ever reads it, and keys are per type. Setting it saves at once in one
transaction, as `UserDefaults` does, so a Cancel's `rollback()` never undoes a preference and `hasChanges` never counts
one. Setting what it already holds saves nothing, the default is never written until it is first set, and a view
reading it refreshes when that one value changes, here or on another device. It merges by key on its type's rules, like
every value.

It may hold `@Asset` properties, and one-sided `@Reference` and `@References` properties, which need the type to be
`Identifiable`, though its `id` names nothing. A relationship answered with `from:` is refused, since its other side
would name `Preferences` rather than the stored value. Deleting a target removes the reference, as it does from any
value. References on a stored value are added and removed through a context, as drafts like any other, or through a
batch, since each reference names the stored row it was read from.

Code outside a view uses the same values:

```swift
let preferences: Preferences = try database.fetch(forKey: "preferences", default: Preferences())   // or context.fetch, observed
try database.transaction { $0.insert(preferences, forKey: "preferences") }
try database.transaction { $0.delete(Preferences.self, forKey: "preferences") }
```

## Queries

`fetch(_:where:sortBy:offset:limit:in:)` and `count(_:where:in:)` take Foundation's own `Predicate` and
`SortDescriptor`:

```swift
let pinned: [Note] = try database.fetch(Note.self, where: #Predicate { $0.isPinned }, sortBy: [SortDescriptor(\.title)], limit: 20)
let tagged: Int = try database.count(Note.self, where: #Predicate { note in note.tags.contains { tag in tag.id == tagID } })
```

A query returns exactly what Swift would: every value of the type decoded, then `filter`, `sorted(using:)`,
`dropFirst(offset)` and `prefix(limit)`. SQLite is only a faster way to that answer. The predicate's expressions become
a `WHERE` clause, each read with its Swift type, each descriptor's key path an `ORDER BY` term, and text compares
through collations and functions that call Swift itself, so `"é"` and `"e\u{301}"` are equal, `count` counts
characters, `localizedStandardContains(_:)` matches as it does in Swift, and `SortDescriptor(\.title)` sorts as Finder
does.

SQLite runs:

- stored properties, also through optional chaining and inside a list's elements, compared with constants or with
  each other, and relationships by their targets' ids, such as `$0.folder.id == id` and `$0.folder.isEmpty`.
- `&&`, `||`, `!`, `??` and the ternary, and arithmetic on integers and `Double`s.
- `count` and `isEmpty` of text, lists, sets and relationships.
- a list's `contains(_:)`, a list's or a relationship's `contains(where:)` and `allSatisfy(_:)`, and a range's
  `contains(_:)`.
- `String`'s `contains(_:)`, `starts(with:)` and `localizedStandardContains(_:)`.

Anything else, such as a computed property, throws `unsupportedPredicate` naming it, as SwiftData does, rather than
decode every value to run it in Swift. Fetch with what SQLite runs, then filter in Swift:

```swift
let overdue: [Note] = try context.fetch(Note.self, where: #Predicate { !$0.isDone }).filter(\.isOverdue)
```

A sort SQLite cannot express runs in Swift on the values the predicate accepts. Linux's Foundation has no localized
comparators and no `localizedStandardContains(_:)` in a predicate, so there a sort by one always runs in Swift.

### Indexes

Without an index, a query reads every value of its type, even for 20 of them. An `Indexed` type names the properties
the database keeps its values in order by, as SwiftData's `#Index` does:

```swift
extension Note: Indexed {
    static var indexes: [[PartialKeyPath<Note>]] { [[\.created], [\.isArchived, \.title]] }
}
```

An index serves a query whose predicate compares its first properties with `==`, and may compare the next with `<`,
`>` or a range, each joined with `&&` at the predicate's top, and whose sort is by the properties after those. So
`[\.isArchived, \.title]` serves `@Records(where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)])`,
which then reads one batch rather than every note, and `[\.created]` serves a sort by `created` either way. A `Bool`
read alone or with `!` counts as `==`. A sort in reverse still keeps values that sort the same in id order, so SQLite
sorts only those.

Text is kept in the order `SortDescriptor(\.title)` sorts it, Finder's on Apple platforms, so an index serves that sort
but not `==` on the text, which compares as `String`'s `==` does. On Linux, where that sort runs in Swift, text is kept
in `String`'s order, so an index serves `==` instead.

Indexes live in the database's file alone and never sync, so adding or removing one changes only how fast queries run.
As the database opens, it builds each new index, rebuilds one whose properties changed, drops one no type names any
more, and refreshes SQLite's statistics where they are stale, so SQLite picks the index that serves a query. Every
index holding text is rebuilt when the system or its language changes how text sorts, at once while the app runs, and
otherwise as the database opens.

## The database

Background work, tools and tests use the database itself. `Database` is a `Sendable` class whose calls are synchronous
except `sync()`. A `Mutex` gives one caller at a time exclusive use of the connection, so it can be shared across
threads and tasks.

```swift
let database = try LocalDatabase(for: Note.self)   // Application Support/<bundle id>/Database/Database.sqlite

try database.transaction { batch in   // the only way the app writes, saved as one SQLite transaction
    batch.insert(note)                  // inserts, or replaces the stored value with the same id
    batch.insert([note, other])
    batch.insert(note, into: folder, at: \.notes)   // as a context does, inserting either value when it is missing
    batch.remove(tag, from: note, at: \.tags)
    batch.delete(old)                   // with its references, following the delete rules
    batch.delete(Note.self, id: "42")
}
let note = try database.fetch(Note.self, id: "42")

let observer = database.observe { transaction in   // until `observer` is released
    if transaction.ids.contains(.init(Note.self, id: "42")) { print("by", transaction.author ?? "the app") }
}
```

`observe` hands every observer each committed transaction, in commit order: the identifiers it saved or removed, and
its `author`, `nil` for the app or the server's type name. A handler runs after the write returns, on the database's
own serial queue, so it may read and write the database, a writer never waits for it, and it hops to the main actor
itself to update the UI. `Snapshot.ID(Note.self, id:)`, with a `zone:` when there is one, names a value among the `ids`.

`Database<Server>` is generic over the server it syncs with, and `LocalDatabase` is `Database<Local>`, which never
syncs. Every value lives in one SQLite file, `file: nil` keeps it in memory, and `Database.defaultFile`, the default
for `file:`, is `Database.sqlite` in a `Database` folder in Application Support, for every server.

A file belongs to no server, so an app built on `Local` can open the same file with a cloud server later and keep every
value. Tokens are saved under the server's type name. When a file opens with a server other than the one that saved
its tokens, those tokens and every tag are dropped and every value waits to be sent, as a never-synced `Local` value
already does, and values in a zone the new server's `Zone` cannot decode, such as one shared from another account, are
deleted. Values without a zone move to the server's `defaultZone` when its `Zone` is not optional. A server whose zone
in the user's own account encodes as a plain string, as `Local`'s `String?` does, keeps those zones across the switch.

Each value is stored under its `Snapshot.ID`, its type's name, its `Identifiable.id` and its zone, written as JSON with
sorted keys and no `null` fields, such as `{"id":"42","type":"Note"}`. Its `type` and `zone` are indexed. Because a
`nil` zone reads the same as a missing one, a server may move from `DefaultZone` to an optional zone without losing what
is stored.

Each registered type's `JSONSchema` is kept in memory. A stored value the current type cannot decode is fetched as
missing. A type's name is its bare name, without its module or enclosing types, so two registered types with one name,
such as `Library.Item` and `Store.Item`, throw as the database opens.

## Zones

Every value has a `zone`, a group of values a server keeps, shares and removes together. The server's `Zone` type
decides how an app names one, and anything else the server needs in an address, such as a CloudKit zone's owner, goes
inside it:

- `DefaultZone`, an enum whose only case is `.default`, means a server without zones. It is stored as absent, and `nil`
  spells it, as it does an optional zone's default.
- An optional zone, such as `String?`, has a default zone, `nil`. `Local` uses `String?`.
- Any other zone, such as `String`, names its default with the server's `static var defaultZone`.

Every call takes `in zone:`, and leaving it out means the server's `defaultZone`, which is `nil` wherever the zone is
`ExpressibleByNilLiteral`:

```swift
try database.transaction { $0.insert(note, in: "work") }
let work = try database.fetch(Note.self, id: "42", in: "work")
try database.transaction { $0.insert(note) }   // the default zone
try database.transaction { $0.delete(zone: "work") }   // every value in it, as deletions that sync
```

A default zone, `.default` or `nil`, is stored as absent, so a server that moves from `DefaultZone` to `String?` keeps
everything it stored.

## Errors

Every call that can fail throws `DatabaseError` as a typed error, except `transaction(_:)`, which also passes on the
closure's own errors. A `catch` can name the case:

```swift
do { notes = try context.fetch(Note.self, where: predicate) } catch .predicate(let error) { alert = error.localizedDescription }
```

| Case | When |
|---|---|
| `table(code:message:)` | SQLite failed: the file could not open, the disk is full, the file is corrupt. `code` is SQLite's result code. |
| `schema(_:)` | A registered type cannot be stored as declared, found as the database opens, or a context or batch cannot reference through a key path. |
| `predicate(_:)` | `Predicate.evaluate` threw while a predicate ran in Swift on a context's drafts. |
| `unsupportedPredicate(_:)` | SQLite cannot run part of a predicate, named in the message, such as a computed property. |
| `server(_:)` | The server failed, with its own error, such as a `CKError` or a `URLError`. |
| `validation(_:)` | Values changed on their way through a server's entities, one line for each change. |
| `closed` | A server's session was used after its database was released. |

`DatabaseError` is a `LocalizedError`, so `localizedDescription` and SwiftUI's `alert(isPresented:error:actions:)` show
the message each case carries.

## Testing and previews

`file: nil` keeps a database in memory, and the SwiftUI modifiers take `inMemory: true`, so a test or a preview never
touches the app's file. `onSetup` hands over the database once it opens, to fill it with samples:

```swift
@Test func archivingHidesANote() throws {
    let database = try LocalDatabase(for: Note.self, file: nil)
    try database.transaction { $0.insert(Note(title: "Groceries", isArchived: true)) }
    #expect(try database.count(Note.self, where: #Predicate { !$0.isArchived }) == 0)
}

#Preview {
    NoteList()
        .database(for: [Note.self], inMemory: true) { result in
            try? result.get().transaction { $0.insert(Note(title: "Sample")) }
        }
}
```

A server's own tests call `database.validate()`, as [Syncing](#syncing) describes.

## Merging

When a server value meets unsynced local changes, the two merge: a registered type, and each of its properties that
conforms to `Mergeable`, settles conflicts by its own rules, and anything left keeps the server's `mergeStrategy` side,
`.ours` unless the server says otherwise. A `LocalDatabase` never merges, since nothing arrives from a server.

A merge never throws. What it cannot settle is handled and logged:

- A body that is not a JSON object is ignored. From a server, its tag is still kept, so the next upload does not
  conflict.
- A declared key the registered type cannot read, such as another version's change of type or a case this app does
  not know, keeps the server's value, so an app never uploads its own shape over it, and the rest of the value
  merges. A missing declared key is an older version's, and a key the type does not declare is a newer version's
  addition, so both merge as usual.
- Stored data that cannot be read gives way: the server's value wins, and an app edit is saved as new.
- An app insert keeps top-level keys its registered type does not declare, so an older app never removes a newer
  version's data.
- An app insert keeps each synced key its registered type cannot read, and saves and sends the rest, so the user's
  edit is kept and another version's data is too. A deletion always applies.

## Syncing

A server conforms to `SyncableServer` and owns how it syncs. [SyncableServer.md](SyncableServer.md) is the guide to
writing one: snapshots, zones, tokens, fetching, sending, engines, assets, validating the round trip and moving a
file between servers. `sync()`
calls `fetchChanges(into:)`, then `sendChanges(from:)`, so every upload carries the server's latest tag, and each works
through a `Session`:

```swift
public protocol SyncableServer: Sendable {
    associatedtype Zone: Hashable & Codable & Sendable = DefaultZone
    associatedtype Token: Codable & Sendable = Never
    associatedtype Schema: Sendable = JSONSchema
    associatedtype Entity: Sendable = Database<Self>.Snapshot          // what the server keeps, such as a CKRecord

    var mergeStrategy: KeepMerge<JSONRepresentation> { get }           // default: .ours
    func schema(for type: any Codable.Type) throws -> Schema           // default: the type's JSONSchema
    func encode(_ snapshots: [Database<Self>.Snapshot], using schemas: [String: Schema]) throws -> [Entity]
    func decode(_ entities: [Entity], using schemas: [String: Schema]) throws -> [Database<Self>.Snapshot]
    func validate(roundTripsIn session: Database<Self>.Session) throws // default: samples of every type
    func start(session: Database<Self>.Session) async throws          // default: does nothing
    func fetchChanges(into session: Database<Self>.Session) async throws
    func sendChanges(from session: Database<Self>.Session) async throws
}

let database = try Database(for: Note.self, server: NotesServer())
try database.validate()   // in a test: samples of every type come back from the server's entities unchanged
try await database.sync()
```

`encode(_:using:)` and `decode(_:using:)` turn snapshots into what the server keeps and back, and both default to the
snapshots themselves. Because they are the server's whole conversion, `validate(roundTripsIn:)` can check it without
the service: it sends samples of every registered type and reference through them, with the values most likely to
change on the way, and throws `DatabaseError.validation` with a line for each one that came back different, such as
`{"id":"n1","type":"Note"} ~ $.created: 786543210.1234567 → 786543210.123`. Nothing calls it on its own. A test calls
`database.validate()`, and a server can call it from `start(session:)`, or check the entities a send really makes
with `validate(_:against:using:)`.

A `Session` is what a server sees of the database. The app never gets one. It hands over each value as a `Snapshot`,
a value of any registered type as JSON with its address and tag, as SwiftData's `DefaultSnapshot` carries a model to a
custom `DataStore`. It reads with `token(for:)`, `tokens()`, `pending()`, `fetch(pending:)`, `fetch(id:)` and
`fetch(_:where:in:)`, which finds the snapshots of one type a `JSONFilter` accepts, such as to join a value with its
references, and writes only through `transaction { batch in }`, which applies every operation in one SQLite
transaction. Each operation is named for the columns of a stored row: `value` (the current JSON), `patch` (the
difference back to the base, the last synced JSON) and `tag` (the server's version of that base). They are
`merge(snapshot:)`, `rebase(snapshot:)` and `revert(id:)`, then `rebase` and `delete` by `id:`, by `zone:` or `All()`,
then `save(failure:for:)` and `save(token:for:)`. [The session](SyncableServer.md#the-session) in the guide shows what
each one writes and when a server calls it. A page and its token go in one transaction, so a sync that stops partway
resumes where it left off.

```swift
try session.transaction { batch in
    for snapshot in page { batch.merge(snapshot: snapshot) }
    batch.save(token: cursor)
}
```

A server converts between snapshots and its own `Entity`, such as `CKRecord`, with `encode(_:using:)` and
`decode(_:using:)`. As the database opens, it asks the server's `schema(for:)` to describe each registered type, and
hands what it returns to the server as `session.schemas`, keyed by type name. By default that is the type's
`JSONSchema`. A server can return its own description instead, worked out once, such as which fields a record holds,
and can throw to refuse a type it can never sync, which fails `Database.init` rather than the type's first send.

References need nothing from a server beyond syncing their rows. The app runs every delete rule and sends what it
deleted. After each session transaction, the database deletes the references of each value the server deleted and,
where two devices each set a `@Reference`, all but the later one, as the app's own changes, so they sync too. Once
`fetchChanges(into:)` returns, it deletes every reference whose value is missing, so a server returns only after
everything it fetched is saved. `session.relationships` tells a server each property's kind and rule, such as
`.cascade` for `Folder.notes`, for one that can enforce a rule exactly as the app does.

A server that syncs on its own schedule, such as one built on `CKSyncEngine`, implements `start(session:)`. The
database calls it once, from `database.start()` or the first `sync()`, and again after it throws. The server may keep
its session to save what arrives between syncs, and call `session.observe` to hear the app's own changes, whose
`author` is `nil`. A session does not keep its database alive: once the database is released, it throws
`DatabaseError.closed`.

A server whose `Token` is `Never`, the default, has nothing to fetch or send, so `sync()` on its database does nothing.
Overlapping calls to `sync()` share work: while one runs, every new call waits for the one run queued after it.

### CloudKit

CloudKit lives in its own package, [swift-record](https://github.com/JonathanStorey/swift-record), whose
`CKRecordServer` syncs the user's private and shared iCloud databases through `CKSyncEngine`, with zones and sharing,
and whose `CKRecordEncoder` and `CKRecordDecoder` turn values into records with real fields.

## Requirements

- Swift 6.3 or later (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS or visionOS 26, or Linux with `libsqlite3-dev`
