# Building views

Show, edit and relate values in SwiftUI with property wrappers and the context in the environment.

## Overview

A view reads and changes the database through the context the `database` modifier puts in the environment. These
property wrappers cover the common work, and the context itself covers the rest:

| Wrapper | Reads | Its `$` |
|---|---|---|
| `@Records` | The values a query finds, as SwiftData's `@Query` does. | Inserts, deletes, loads more, and hands each row a `Binding`. |
| `@Record` | One value, handed over as a value or an id. | A `Binding` that drafts edits. `nil` changes nothing. |
| `@Recordable` | One value, writable without `$`, as `@Bindable` is. | A `Binding` that drafts edits. `nil` deletes the value. |
| `@References`, `@Reference` | The values one reference property of a model points at, as the model declares it. | Adds and removes references, and edits each target. |
| `@DataStorage` | One value stored under a key, as `@AppStorage` does, synced and merged. | A `Binding` that saves at once. |
| `@Environment(LocalDatabase.Context.self)` | Anything else. | `save()`, `rollback()`, `refresh()`, `failure(of:)`. |

Every change a wrapper makes is a draft in the context, as [Working with a context](Context.md) describes, so it shows
in every view at once and saves with the context. Each wrapper refreshes its view only for what it read, so editing one
note refreshes that note's row, not every list on screen. `databaseUndo()` and `onDatabaseError(perform:)` connect the
context to the window's undo and to an alert.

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

Every wrapper below reads the context and the zone they set.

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
        // An empty search shows every note, since no title contains "" as `localizedStandardContains` sees it.
        let predicate: Predicate<Note>? = search.isEmpty ? nil : #Predicate { $0.title.localizedStandardContains(search) }
        _matches = Records(where: predicate, sortBy: [SortDescriptor(\.title)])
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
in every zone stay until it saves. `@References` and `@Reference` read the zone of the value they belong to, since a reference
lives beside its value, and `@DataStorage` follows the environment as `@Records` does.

> [!IMPORTANT]
> A query that fails, such as one whose predicate names a computed property, shows no values. Since that is a mistake
> in the code, which fails the same way on every run, a debug build reports it as an Xcode runtime warning, purple in
> the issue navigator, as SwiftUI reports its own misuse. So do `@References`, `@Reference` and `@DataStorage`, for a type
> not registered. A failure of the file itself, such as a full disk, is only logged, since the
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
view while it is open. A view handed a value or an id instead reads it with `@Record`, which shows one value,
drafts included, and edits it through `$`:

```swift
struct NoteDestination: View {
    @Record var note: Note?

    init(id: Note.ID) { _note = Record(Note.self, id: id) }   // from navigationDestination(for: Note.ID.self)

    var body: some View {
        if let title = Binding($note)?.title { TextField("Title", text: title) }
    }
}
```

`@Record`'s value is get-only, and `$` is a `Binding<Note?>`:

- **An edit of the same value** is drafted, as a row's binding drafts it.
- **Another value** is drafted as it is, which a saved one unchanged is not, and the record follows its id.
- **`nil`** changes nothing. A record never deletes the value it shows: the context does, as `delete(_:in:)`.

A value read by id is found in `in:`'s zone, else the environment's `databaseZone`, and shows as soon as anything
inserts it. A value a reference points at is `@Reference`'s, whose binding's `nil` removes the reference, as
[Show a value's references](#show-a-values-references) shows.

### Change a value directly with `@Recordable`

`@Recordable` reads one value as `@Record` does, but its value is writable, as `@State` and `@Bindable` are, so an
action changes it without `$`:

```swift
struct NoteEditor: View {
    @Recordable var note: Note?
    init(note: Note) { _note = Recordable(note) }   // or Recordable(Note.self, id: id)

    var body: some View {
        if let title = Binding($note)?.title { TextField("Title", text: title) }
        Button("Clear Title") { note?.title = "" }
        Button("Delete", role: .destructive) { note = nil }
    }
}
```

Setting `note`, or `$note`:

- **An edit of the same value** is drafted.
- **Another value** is drafted as it is, and the property follows its id.
- **`nil`** deletes the note shown, by its rules, as a draft that undo and `rollback()` bring back.

A new value works as is: `Recordable(Note())` shows the empty note though the context has none, and inserts it only
once it changes, compared by its JSON, so an editor opened on a new note and left at once inserts nothing. The value
handed over is kept for the view's life, as `@State(initialValue:)` keeps its first, so a parent that makes a new note
on every render keeps showing the first one. A note the context has is always read from the context.

It holds only the id, so it never knows whether the note came from a query, a relationship or code, and it reads and
writes in the environment's `databaseZone`, with no `in:`. Show a value from another zone under
`.databaseZone(_:)` naming it, or a write saves a copy in the environment's zone.

> [!WARNING]
> A `Picker` with a "None" row bound to `$note` deletes the note it shows. To choose which value a property points
> at, bind the picker to a `@Reference`'s `$folder.binding`, whose `nil` removes only the reference.

### Pass a value to a child view

None of `@Record`, `@Recordable` or `@Records` takes `init(wrappedValue:)`, so a child view's memberwise initializer
takes the wrapper itself, as one with `@Binding` takes a `Binding`, and the child needs no `init`. A reference is
handed over as the model's `$` twin, in an `init`:

```swift
struct NoteHeader: View {
    @Record var note: Note?
}

NoteHeader(note: Record(note))

struct NoteBadges: View {
    @References var tags: [Tag]
    init(note: Note) { _tags = note.$tags }
}
```

The values stay get-only in the child, which changes them only through `$`.

> [!IMPORTANT]
> A view given a plain `let note: Note` shows that copy, as any struct does, and never hears a change made after it
> was handed over. Pass a `Binding`, a `Record`, or the model's `$tags`.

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
        FolderForm(folder: folder)   // its @Records and @References read and change `editor`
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

A view declares the same attribute its model does, and is handed the model's `$` twin, so it reads the values that
property points at, live from the context. A tag added anywhere, by this view, another view or another device, shows
at once:

```swift
struct NoteTags: View {
    @References private var tags: [Tag]
    @Reference private var folder: Folder?
    @Records(sortBy: [SortDescriptor(\.name)]) private var folders: [Folder]

    init(note: Note) {
        _tags = note.$tags
        _folder = note.$folder
    }

    var body: some View {
        Form {
            Picker("Folder", selection: $folder.binding) {
                Text("None").tag(Folder?.none)
                ForEach(folders) { Text($0.name).tag(Optional($0)) }
            }
            Section("Tags") {
                ForEach($tags) { $tag in TextField("Name", text: $tag.name) }
                    .onDelete { $tags.remove(atOffsets: $0) }
                Button("Add Tag") { $tags.insert(Tag(name: "New")) }
            }
        }
    }
}
```

`note.$tags` needs nothing else, since it names the value it belongs to, so a view can be handed it alone. Its type,
`References<Tag>`, is both the view's storage and its `$`.

- **A list**, from `@References`, reads as an array in the order the references were added. `$tags.insert(_:)` adds a
  reference last and returns `false` when the value is already there, `$tags.remove(_:)` removes one,
  `$tags.remove(atOffsets:)` serves `onDelete`, and
  `ForEach($tags) { $tag in … }` edits each tag itself. A new tag is inserted with its reference.
- **One value**, from `@Reference`, reads as an optional. `$folder.insert(_:)` points the reference at another value,
  `$folder.remove()` removes it, and `$folder.binding` is a `Binding<Folder?>`: setting another value points the
  reference at it, `nil` removes the reference, and an edit of the same value is drafted. A `Picker` works with it
  directly, as above, when the type is `Hashable`.

Removing a reference never deletes either value. A list has no `move`, since a reference's place is when it was added.
Outside a view, `context.insert(tag, into: note.tags)` and `context.remove(tag, from: note.tags)` change them,
`context.fetch(note.tags)` reads the values, and `context.fetchCount(note.tags)` counts them without decoding any.

### Read through references

A view's references are set up in `init` from a value the view already has, so reading a reference of a reference,
such as an invoice's lines and then each line's track, takes one view for each step:

```swift
ForEach(lines) { LineRow(line: $0) }   // lines: @References [InvoiceLine]

struct LineRow: View {
    let line: InvoiceLine
    @Reference private var track: Track?
    init(line: InvoiceLine) { self.line = line; _track = line.$track }

    var body: some View { LabeledContent(track?.name ?? "Deleted", value: line.total, format: .currency(code: "USD")) }
}
```

A step the view only reads needs no view of its own: `context.fetch(line.track)` reads the track, drafts included, and
refreshes the view when it changes, as every context read does.

```swift
ForEach(lines) { line in Text((try? context.fetch(line.track))?.name ?? "Deleted") }
```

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

A context records each change with its `undoManager`. `databaseUndo()` gives it the window's, which the Edit menu and
shake to undo already drive, as `isUndoEnabled: true` does for SwiftData:

```swift
WindowGroup {
    NoteList()
        .databaseUndo()
}
.database(for: [Note.self])
```

The context follows the window's manager as it changes, and `databaseUndo(false)` stops recording. Windows share the
`mainContext`, so it records with the manager of the window that set it last. A context made in code sets
`context.undoManager` itself.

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

## Show errors no call throws

`save()`, `refresh()` and every context call throw to their caller. An autosave, an autosync, and a write through a
wrapper, such as `$notes.insert(_:)` or a `Binding` edit, have no caller to throw to, so they log the error, and
`onDatabaseError(perform:)` hands it to a view:

```swift
@State private var failure: DatabaseError?

NoteList()
    .onDatabaseError { failure = $0 }
    .alert(isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }), error: failure) {}
```

A context hands each error to one handler: the view that appeared last, until it disappears. Autosync reports to the
`mainContext`'s. A mistake in the app's code, such as an unregistered type, also shows as an Xcode runtime warning.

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
- **`@References` and `@Reference`** hear their property gaining or losing a reference, and edits to a target they
  show.
- **`@DataStorage`** hears its one value.

A transaction the database commits, such as a sync, refreshes each value it names and each list of its types. A copy
held in a plain property never refreshes, which is why a detail view reads through a `Binding`, a model's `$` twin or
an id.
