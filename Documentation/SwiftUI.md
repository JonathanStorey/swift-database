# Building views

Show, edit and relate values in SwiftUI with three property wrappers and the context in the environment.

## Overview

A view reads and changes the database through the context the `database` modifier puts in the environment. Three
property wrappers cover the common work, and the context itself covers the rest:

| Wrapper | Reads | Its `$` |
|---|---|---|
| `@Records` | The values a query finds, as SwiftData's `@Query` does. | Inserts, deletes, loads more, and hands each row a `Binding`. |
| `@Referenced` | The values one `@Reference` or `@References` property points at. | Adds and removes references, and edits each target. |
| `@DataStorage` | One value stored under a key, as `@AppStorage` does, synced and merged. | A `Binding` that saves at once. |
| `@Environment(LocalDatabase.Context.self)` | Anything else. | `save()`, `rollback()`, `undoManager`, `refresh()`, `failure(of:)`. |

Every change a wrapper makes is a draft in the context, as [Working with a context](Context.md) describes, so it shows
in every view at once and saves with the context. Each wrapper refreshes its view only for what it read, so editing one
note refreshes that note's row, not every list on screen.

## Put the database in the environment

```swift
@main struct NotesApp: App {
    var body: some Scene {
        WindowGroup { NoteList() }
            .database(for: [Folder.self, Note.self, Tag.self, Preferences.self])
    }
}
```

The modifier opens the database once and shares its `mainContext` with every window, as
[Open the database in an app](Setup.md#open-the-database-in-an-app) describes. Views read the context by its type,
`LocalDatabase.Context` here, or `Database<YourServer>.Context` with a server, which a typealias keeps short:

```swift
typealias AppDatabase = Database<NotesServer>

struct NoteList: View {
    @Environment(AppDatabase.Context.self) private var context
}
```

Two modifiers scope the views inside them, as `modelContext(_:)` and `font(_:)` do:

- **`databaseContext(_:)`** gives them another context, such as one a sheet saves or drops on its own, as
  [Edit a value with Save and Cancel](#edit-a-value-with-save-and-cancel) shows.
- **`databaseZone(_:)`** gives them another zone, such as one shared with the user, as
  [Show a list](#show-a-list) shows.

Every wrapper below either reads what it set.

## Show a list

```swift
struct NoteList: View {
    @Records(where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List(notes) { note in
            Text(note.title)
        }
    }
}
```

The values are read-only, drafts included, in sort order. A query that depends on a view's input is made in `init`:

```swift
struct SearchResults: View {
    @Records private var matches: [Note]

    init(search: String) {
        _matches = Records(where: #Predicate { $0.title.localizedStandardContains(search) }, sortBy: [SortDescriptor(\.title)])
    }
}
```

Without `in:`, a list reads the zone the nearest `databaseZone(_:)` set, or `Zone.default` without one. So one view
shows any zone, chosen where it is presented, and its own context calls follow along with `in: zone`:

```swift
struct NoteList: View {
    @Environment(LocalDatabase.Context.self) private var context
    @Environment(\.databaseZone) private var zone
    @Records(sortBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List(notes) { Text($0.title) }
            .toolbar { Button("New Note") { context.insert(Note(), in: zone) } }
    }
}

NoteList()                         // the user's own notes
NoteList().databaseZone("Work")    // the same view, another zone
```

`@Records(in: sharedZone)` reads one zone whatever the environment says. Every zone shares the context, whose drafts
in every zone stay until it saves. `@Referenced` reads the zone of the value it belongs to, since a reference lives
beside its value, and `@DataStorage` follows the environment as `@Records` does.

> [!IMPORTANT]
> A query that fails, such as one whose predicate names a computed property, shows no values. Since that is a mistake
> in the code, which fails the same way on every run, a debug build reports it as an Xcode runtime warning, purple in
> the issue navigator, as SwiftUI reports its own misuse. So do `@Referenced` and `@DataStorage`, for a type not
> registered. A failure of the file itself, such as a full disk, is only logged, since the
> next save throws it too, as [Catch mistakes while you build](Setup.md#catch-mistakes-while-you-build) lists.
> [Query values](Context.md#query-values) lists what a predicate can say.

## Show a long list in batches

A `batchSize` loads the first values only, and `loadMore()` adds the next batch, for a list that grows as it scrolls:

```swift
struct NoteList: View {
    @Records(sortBy: [SortDescriptor(\.created, order: .reverse)], batchSize: 50) private var notes: [Note]

    var body: some View {
        List(notes) { note in
            Text(note.title)
                .onAppear { if note.id == notes.last?.id { $notes.loadMore() } }
        }
        .overlay(alignment: .bottom) {
            if $notes.count < $notes.totalCount { ProgressView() }
        }
    }
}
```

The loaded values are always the first in sort order, so rows keep their places as batches load, and a value added or
deleted elsewhere shifts the rest by one. `totalCount` counts every value the query finds, loaded or not. Mark the
property the list sorts by `@Indexed`, here `created`, so each batch reads only its own values, as
[Modeling data](Models.md#index-what-a-large-list-filters-and-sorts-by) shows.

> [!NOTE]
> The view remembers how many batches it loaded, so a new predicate, such as a new search, keeps them. Give the view a
> new identity with `.id(search)` to start again from one batch.

## Add, edit and delete rows

`$notes` changes the list through the context, and `ForEach($notes)` hands each row a `Binding` that edits its value
as a draft:

```swift
struct NoteList: View {
    @Records(sortBy: [SortDescriptor(\.title)]) private var notes: [Note]

    var body: some View {
        List {
            ForEach($notes) { $note in
                TextField("Title", text: $note.title)
            }
            .onDelete { try? $notes.delete(atOffsets: $0) }
        }
        .toolbar {
            Button("New Note") { $notes.insert(Note()) }
        }
    }
}
```

Each keystroke is a draft, so the change shows everywhere the note is read, and typing refreshes only that row. A new
value appears wherever the sort puts it. A delete follows each delete rule, as
[Delete related values](Models.md#delete-related-values) describes. Drafts save when the context does: the
`mainContext` saves as the app stops being active, and a Save button can call `context.save()` sooner.

## Show a value in a detail view

A detail view stays current when it reads its value through the context, not from a copy. The simplest way is the
row's `Binding`:

```swift
List {
    ForEach($notes) { $note in
        NavigationLink(note.title) { NoteDetail(note: $note) }
    }
}

struct NoteDetail: View {
    @Binding var note: Note

    var body: some View {
        Form {
            TextField("Title", text: $note.title)
            Toggle("Archived", isOn: $note.isArchived)
        }
    }
}
```

The `Binding` reads the note from the context each time, so a change synced from another device shows in the detail
view while it is open. A view handed a value, an id or a reference instead reads it with `@Record`, which shows one
value, drafts included, and edits it through `$`:

```swift
struct NoteDestination: View {
    @Record private var note: Note?
    @Record private var folder: Folder?

    init(id: Note.ID, folder: Reference<Folder>) {
        _note = Record(Note.self, id: id)   // from navigationDestination(for: Note.ID.self)
        _folder = Record(folder)            // the note's `@Reference var folder`
    }

    var body: some View {
        if let title = Binding($note)?.title { TextField("Title", text: title) }
        Picker("Folder", selection: $folder) { … }
    }
}
```

`@Record`'s value is get-only, and `$` is a `Binding<Note?>`:

- **An edit of the same value** is drafted, as a row's binding drafts it.
- **Another value** is drafted as it is, which a saved one unchanged is not, and then shown: a record read by id
  follows the new id, and one read through a reference points the reference at it.
- **`nil`** removes a reference, and otherwise changes nothing. A record never deletes the value it shows.

A value read by id is found in `in:`'s zone, else the environment's `databaseZone`, and shows as soon as anything
inserts it.

> [!IMPORTANT]
> A view given a plain `let note: Note` shows that copy, as any struct does, and never hears a change made after it
> was handed over. Pass a `Binding`, or give `@Record` the value, its id or a `Reference`.

## Edit a value with Save and Cancel

A form that edits a few properties edits a copy, and only Save hands it back:

```swift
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

An editor that also adds and removes references, or edits several values, gives its views a context of their own.
Nothing it does reaches the rest of the app until it saves, and Cancel simply lets it go:

```swift
struct FolderEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var editor: LocalDatabase.Context
    let folder: Folder

    init(folder: Folder, database: LocalDatabase) {
        self.folder = folder
        _editor = State(initialValue: LocalDatabase.Context(database))
    }

    var body: some View {
        FolderForm(folder: folder)   // its @Records and @Referenced read and change `editor`
            .databaseContext(editor)
            .toolbar {
                Button("Save") { try? editor.save(); dismiss() }
                Button("Cancel", role: .cancel) { dismiss() }
            }
    }
}
```

> [!IMPORTANT]
> `rollback()` drops every draft in its context, not one view's. Calling it on the shared `mainContext` for a Cancel
> button also drops unsaved edits made anywhere else in the app. Use a copy or a context of the editor's own instead.

## Show a value's references

`@Referenced` reads the values one reference property points at, live from the context, so a tag added anywhere,
by this view, another view or another device, shows at once:

```swift
struct NoteTags: View {
    @Referenced private var tags: [Tag]
    @Referenced private var folder: Folder?
    @Records(sortBy: [SortDescriptor(\.name)]) private var folders: [Folder]

    init(note: Note) {
        _tags = Referenced(note.tags)
        _folder = Referenced(note.folder)
    }

    var body: some View {
        Form {
            Picker("Folder", selection: $folder) {
                Text("None").tag(Folder?.none)
                ForEach(folders) { Text($0.name).tag(Optional($0)) }
            }
            Section("Tags") {
                ForEach($tags) { $tag in TextField("Name", text: $tag.name) }
                    .onDelete { try? $tags.remove(atOffsets: $0) }
                Button("Add Tag") { $tags.append(Tag(name: "New")) }
            }
        }
    }
}
```

`Referenced(note.tags)` needs nothing else, since a reference property carries the value it belongs to, so a view can
be handed `note.tags` or `note.folder` alone.

- **A list**, from `@References`, reads as an array in the order the references were added. `$tags.append(_:)` adds a
  reference last and returns `false` when the value is already there, `remove(atOffsets:)` removes references, and
  `ForEach($tags) { $tag in … }` edits each tag itself. A new tag is inserted with its reference.
- **One value**, from `@Reference`, reads as an optional. Its `$` is a `Binding`: setting another value points the
  reference at it, setting `nil` removes the reference, and setting an edit of the same value saves the edit as a
  draft. A `Picker` works with it directly, as above, when the type is `Hashable`.
- **One element** of a list is a `Reference` too, so a row can be handed one and read it alone:

```swift
ForEach(note.tags) { TagRow(tag: $0) }

struct TagRow: View {
    @Referenced private var tag: Tag?
    init(tag: Reference<Tag>) { _tag = Referenced(tag) }

    var body: some View { Text(tag?.name ?? "") }
}
```

Removing a reference never deletes either value. A list has no `move`, since a reference's place is when it was added.

## Show a query or references with one wrapper

`@RecordList` is a newer wrapper that does what `@Records` and a `@Referenced` list do, and its type says which:

```swift
@RecordList(sortBy: [SortDescriptor(\.title)]) var notes: [Note]   // a query: `Source` is `Never`
@RecordList<Tag, Note> var tags: [Tag]                               // a note's tags

init(note: Note) { _tags = RecordList(note.tags, sortBy: [SortDescriptor(\.name)]) }
```

Each `$` offers only what fits its kind, checked as the app compiles:

| | A query (`Source == Never`) | References (`Source: Identifiable`) |
|---|---|---|
| Add | `insert(_:)` drafts the value | `append(_:)` adds a reference, and inserts a new value |
| Take out | `delete(_:)`, `delete(atOffsets:)` delete values | `remove(_:)`, `remove(atOffsets:)` remove references, and both values stay |
| Long lists | `batchSize:`, `loadMore()`, `totalCount` | every value loads |
| Order | `sortBy:` in SQLite | the order they were added, or `sortBy:` |

A query always has parentheses, as `@RecordList() var notes: [Note]`: without them Swift has no initializer to infer
`Source` from.

`ForEach($tags) { $tag in … }` edits each value itself as a draft, whichever kind it is. References given to a
`@RecordList` must belong to its `Source`: those of another type show no values and are an Xcode runtime warning.

## Keep settings that sync

Some values must exist exactly once, such as the app's preferences or a shared zone's settings. A model with a new
`UUID` makes one on each device, and two devices that both launch make two, with no good way to pick one. `@DataStorage`
stores a value under a key instead, so every device reads and writes the same value, and changes from different devices
merge property by property:

```swift
struct Preferences: Codable {
    var isCompact: Bool = false
    var sortOrder: SortOrder = .title
}

struct SettingsView: View {
    @DataStorage("preferences") private var preferences = Preferences()
    @DataStorage("team", in: sharedZone) private var team = TeamSettings()

    var body: some View {
        Form {
            Toggle("Compact Rows", isOn: $preferences.isCompact)
            Picker("Sort By", selection: $preferences.sortOrder) { … }
        }
    }
}
```

It works as `@AppStorage` does, with three differences that make it the right home for settings that follow the user:

- **It syncs and merges.** One device turning on compact rows while another changes the sort order keeps both.
  `@AppStorage` stays on one device, and `NSUbiquitousKeyValueStore` keeps whichever write came last.
- **It holds any registered `Codable` type**, not only property-list values, including `@Asset` properties and
  one-sided references.
- **It is per zone.** `@DataStorage("team", in: sharedZone)` is one value for everyone sharing that zone.

Register the stored type with the rest, as `Preferences.self` above. Setting the value, or one of its properties
through `$preferences`, saves it at once in its own transaction, as `UserDefaults` does, so `save()`, `rollback()`,
undo and `hasChanges` never touch it. The default is returned, never written, until the value is first set, so two
devices showing defaults have nothing to merge. Keys are per type, and a stored value never appears in a query of its
type.

## Undo with the Edit menu and shake

A context records each change with its `undoManager`, usually the window's, which the Edit menu and shake to undo
already drive:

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

One undo takes back everything one event changed, such as a delete with everything its rules reached.
[Undo changes](Context.md#undo-changes) describes how undo meets changes from other devices.

## Sync and show what the server refused

The database `.database(for:server:)` opens syncs on its own, as its `autosync:` says, so a view only adds pull to
refresh:

```swift
List { … }
    .refreshable { try? await context.refresh() }
```

`refresh()` returns once the context shows what the sync brought in, so the spinner stops at the right moment.
[Start syncing](Setup.md#start-syncing) describes when a database syncs.

A server may refuse a value until the app changes it, such as a record that is too large. A row can show why:

```swift
if let failure = try? context.failure(of: note) {
    Label(failure.localizedDescription, systemImage: "exclamationmark.icloud")
}
```

The view refreshes when the server records or clears a failure, and the next save of the value clears it.

## Preview with sample data

`inMemory: true` keeps a preview away from the app's file, and `onSetup` fills the database once it opens:

```swift
#Preview {
    NoteList()
        .database(for: [Folder.self, Note.self, Tag.self], inMemory: true) { result in
            try? result.get().transaction { batch in
                batch.insert([Note(title: "Groceries"), Note(title: "Packing list")])
            }
        }
}
```

Without any `database` modifier, the wrappers show no values and their changes go nowhere.

## How views stay current

Each wrapper keeps what it read and refreshes its view only when something it read changes:

- **A list** hears values of its type coming and going, edits to a property its predicate or sort reads, and edits to
  a value it shows, which reads that value again rather than the whole list.
- **A row** that reads its value through `$notes` or a `Binding` hears only that value, so typing in one row
  refreshes that row alone.
- **`@Referenced`** hears its property gaining or losing a reference, and edits to a target it shows.
- **`@DataStorage`** hears its one value.

A transaction the database commits, such as a sync, refreshes each value it names and each list of its types. A copy
held in a plain property never refreshes, which is why a detail view reads through a `Binding`, a `Reference` or an
id.
