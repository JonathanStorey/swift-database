# Working with a context

Read, edit, save and delete values from code, follow changes from other devices, and write from the background.

## Overview

A `Database.Context` is where the app edits values, as `ModelContext` is in SwiftData. It is a `@MainActor`,
`@Observable` class. Each change is a **draft** that every read through the context sees at once, until `save()`
writes every draft in one transaction or `rollback()` drops them. Views use the same context through the SwiftUI
wrappers in [Building views](SwiftUI.md), so everything here also explains what they do.

The database itself is the other way in. It is `Sendable`, so background tasks, tools and tests read it and write it
directly, with no drafts:

| Use | When |
|---|---|
| A context | The user is editing: changes should show at once, merge with what syncs meanwhile, save or cancel together, and undo. |
| The database | Work off the main actor: imports, exports, maintenance and tests. Every write is a transaction that saves at once. |

## Make a context

`database.mainContext` is the context views share, made on first use, as `ModelContainer.mainContext` is. It saves
on its own when the app stops being active. Make another context for drafts kept apart from it:

```swift
let context: LocalDatabase.Context = database.mainContext
let editor = LocalDatabase.Context(database)                    // its own drafts, saved only when asked
```

Each context follows its database for as long as it lives, and keeps the database alive. Code that is not already on
the main actor reaches a context with `await MainActor.run { … }`, or by marking the function `@MainActor`, as a
command-line tool's `main()` can be.

## Edit and save a value

A value is a struct, so an edit is a copy until the context gets it back:

```swift
@MainActor func rename(_ id: Note.ID, to title: String, in context: LocalDatabase.Context) throws {
    guard var note: Note = try context.fetch(Note.self, id: id) else { return }
    note.title = title
    context.insert(note)
    try context.save()
}
```

- **`insert(_:in:)`** opens or replaces the draft of a value with that id, in `Zone.default` unless it names
  another. It is an upsert: the same call adds a new value and changes a saved one. A value inserted exactly as
  it is saved is no change.
- **`fetch`** and **`fetchCount`** read each draft first, then the database, so the edit shows at once everywhere the
  context is read.
- **`save()`** writes every changed draft, in every zone, in one transaction. Each one merges onto whatever was saved
  since the draft opened, such as a change that synced while the user typed, and the draft wins where both changed one
  key. When `save()` throws, nothing is written and every draft stays.
- **`rollback()`** drops every draft, references included, so reads show the saved values again.
- **`hasChanges`** says whether `save()` has anything to write.

## Work in another zone

Every call works in `Zone.default` unless it names another with `in:`, as the database and its batches
do. One context keeps drafts in any number of zones, and `save()`, `rollback()` and undo cover them all:

```swift
var agenda: Note = try context.fetch(Note.self, id: id, in: sharedZone) ?? Note(id: id)
agenda.title = "Agenda"
context.insert(agenda, in: sharedZone)
try context.save()
```

A value does not know the zone it was fetched from, so a value from another zone goes back with `in:`. Without it,
`insert` drafts a new value in the default zone, which is how a value is copied from one zone to another.

A context call never reads the environment's `databaseZone`, as `@Records` does, since a context is not a view. A view
that shows the zone `databaseZone(_:)` chose reads it with `@Environment(\.databaseZone)` and passes it with `in:`, as
[Show a list](SwiftUI.md#show-a-list) shows.

## Keep edits apart in a second context

An editor whose changes are saved or dropped together uses a context of its own. Its drafts are invisible to every
other context until it saves:

```swift
@MainActor func editFolder(_ id: Folder.ID, in database: LocalDatabase) throws -> LocalDatabase.Context {
    let editor = LocalDatabase.Context(database)
    guard var folder: Folder = try editor.fetch(Folder.self, id: id) else { return editor }
    folder.name = "Archive"
    editor.insert(folder)
    try editor.insert(Note(title: "Moved here"), into: folder.notes)
    return editor   // the caller saves it with try editor.save(), or drops it
}
```

When it saves, the main context follows the transaction like any other, so its views refresh. When two contexts change
one key of one value, the later save keeps its own.

Views show such a context with `databaseContext(_:)`, as
[Edit a value with Save and Cancel](SwiftUI.md#edit-a-value-with-save-and-cancel) shows.

## Query values

`fetch(_:where:sortBy:offset:limit:)` and `fetchCount(_:where:)` take Foundation's `Predicate` and `SortDescriptor`:

```swift
let pinned: [Note] = try context.fetch(Note.self, where: #Predicate { $0.isPinned }, sortBy: [SortDescriptor(\.title)], limit: 20)
let archived: Int = try context.fetchCount(Note.self, where: #Predicate { $0.isArchived })
let tagged: [Note] = try context.fetch(Note.self, where: #Predicate { note in note.tags.contains { $0.id == tagID } })
```

A query returns exactly what Swift would: every value of the type decoded, then `filter`, `sorted(using:)`,
`dropFirst(offset)` and `prefix(limit)`. SQLite is only a faster way to that answer. Text compares as `String` does, so
`"é"` written as one character equals `"e"` with a combining accent, `count` counts characters, and
`SortDescriptor(\.title)` sorts as Finder does. A context lays its drafts over the database's answer, so a drafted
note that no longer matches drops out, and one that now matches joins, in its sorted place.

SQLite runs these parts of a predicate:

- Stored properties, also through optional chaining and inside a list's elements, compared with constants or with
  each other.
  `<` and its kin order numbers, `Date`s and text as Swift does. A `Decimal` orders from its exact stored digits, so a
  price query agrees with Swift past the 17 digits a `Double` keeps, though no index serves it.
- References through the property itself, such as `$0.folder?.id == id`, `$0.folder == nil`, `$0.folder == folder`,
  `$0.tags.contains { $0.id == tagID }`, `$0.tags.contains(tag)`, `$0.tags.isEmpty` and `$0.tags.count`, and the
  targets' own stored properties, such as `$0.tags.contains { $0.name == "Rock" }`, `allSatisfy` or
  `$0.folder?.name == "Work"`.
- `&&`, `||`, `!`, `??` and the ternary operator, and arithmetic on integers and `Double`s.
- `count` and `isEmpty` of text, lists, sets and references.
- A list's `contains(_:)`, `contains(where:)` and `allSatisfy(_:)`, and a range's `contains(_:)`.
- `String`'s `contains(_:)`, `starts(with:)` and `localizedStandardContains(_:)`.

Anything else, such as a computed property or a method of your own, throws `DatabaseError.unsupportedPredicate`
naming it, rather than decode every value of the type to run it in Swift. Fetch with what SQLite runs, then filter:

```swift
let overdue: [Note] = try context.fetch(Note.self, where: #Predicate { !$0.isDone }).filter(\.isOverdue)
```

A sort SQLite cannot express, such as one by a computed property, runs in Swift on the values the predicate accepts.

> [!NOTE]
> Linux's Foundation has no localized comparison, so there `localizedStandardContains(_:)` cannot appear in a
> predicate, and a sort by a localized comparator runs in Swift.

## Relate and unrelate values

A context adds and removes references from either side, keeping each relationship's kind:

```swift
try context.insert(note, into: folder.notes)    // takes the note out of its old folder
try context.insert(folder, into: note.folder)   // the same, from the note's side
try context.insert(tag, into: note.tags)        // a new tag is inserted with the reference
try context.remove(tag, from: note.tags)        // both values stay
```

Each call names the property itself, `note.tags`, which it reads once to learn which property of which note it is.
A reference is written in the zone its holder was fetched from, since references never cross zones. A holder made in
code has no such zone, so it is the zone the context inserted it in, else the default zone. Each call throws
`DatabaseError.schema` when it is handed something other than a reference property, such as a plain array.

A model holds no references, only where they are, so a context reads them live, drafts included:

```swift
let folder: Folder? = try context.fetch(note.folder)
let tags: [Tag] = try context.fetch(note.tags)
let notes: [Note] = try context.fetch(\Folder.notes, of: folderID)   // without fetching the folder
let count: Int = try context.fetchCount(note.tags)                   // as fetch reads them, without decoding any
```

The database reads saved references the same way, as `database.fetch(note.tags)` or
`database.fetch(\Folder.notes, of: folderID)`.

## Delete values

```swift
try context.delete(note)
try context.delete(Folder.self, id: folderID)                       // and its notes, which cascade
try context.delete(Note.self, where: #Predicate { $0.isArchived })  // each one by its rules
try context.delete(zone: sharedZone)                                 // everything in it
```

Each delete is a draft like any other change. Reads leave the values out at once, `save()` deletes them, and
`rollback()` brings them back. A delete finds everything its rules reach before it changes anything, against the
context's drafts, then deletes every reference of each value it deletes. The single-value deletes return the value as
it was, and `delete(_:where:)` returns every value it deleted.

`delete(zone:)` deletes what the zone holds when it is called. A value another device adds to the zone before the save
stays.

## Undo changes

On Apple platforms, a context records each change with its `undoManager`, as `ModelContext` does. In SwiftUI,
`databaseUndo()` gives it the window's. Outside SwiftUI, give it a manager of its own:

```swift
let undo = UndoManager()
context.undoManager = undo

context.insert(renamed)
undo.undo()   // the draft is back as it was
```

The manager groups the changes of one event, so one undo takes back a whole `delete` with everything its rules reached.
Undoing puts back what each change replaced, merged onto whatever changed since, so a key another device saved in the
meantime keeps that change. Undo after `save()` is a new change, which the next save writes, as in Core Data.
`rollback()`, or setting another manager, forgets everything the context could undo. Values stored under a key save at
once and are never undone.

## Save automatically

A context saves only when asked, except as its `autosave` says:

| `autosave` | Saves |
|---|---|
| `.whenInactive`, the `mainContext`'s default | As the app stops being active: a window losing focus or the app switcher on iOS, iPadOS and visionOS, and another app becoming active or the app quitting on macOS. |
| `.whenIdle(for: .seconds(5))` | After a pause in editing, and also `.whenInactive`. |
| `nil`, the default for a context you make | Only when the app calls `save()`. |

This is quieter than SwiftData, which saves soon after each change, because every save here is a transaction a server
sends. `save()` and `rollback()` cancel a pending autosave. An autosave that fails keeps every draft and logs the
error, and the next one tries again, so code that must hear a failure calls `save()` itself. Off Apple platforms, such
as on Linux, `.whenInactive` never fires.

## Follow changes from elsewhere

A context follows every transaction its database commits, from the server, from the database itself and from other
contexts. A draft nobody edited takes the new value, an edit is merged onto it as `save()` would merge it, and a
drafted reference to a value deleted elsewhere is dropped.

Because the context is `@Observable` and every read tells Observation what it read, code outside SwiftUI can follow a
query with `withObservationTracking`, reading again after each change:

```swift
@MainActor func followTitles(in context: LocalDatabase.Context) {
    withObservationTracking {
        print((try? context.fetch(Note.self, sortBy: [SortDescriptor(\.title)]).map(\.title)) ?? [])
    } onChange: {
        Task { @MainActor in followTitles(in: context) }
    }
}
```

From iOS 26 and macOS 26, `Observations` does the reading again for you:
`for await titles in Observations({ (try? context.fetch(Note.self).map(\.title)) ?? [] }) { print(titles) }`.

A read observes exactly what it depends on. A query hears values of its type coming and going, edits to the
properties its predicate and sort read, and edits to the values it returned. A `fetch(_:id:)` hears that one value.

The database also reports each committed transaction directly, which suits code that keeps its own state, such as a
search index:

```swift
let observer = database.observe { transaction in   // until `observer` is released
    let notes: [Note.ID] = transaction.ids.filter { $0.type == "Note" }.compactMap { try? JSONDecoder().decode(Note.ID.self, from: Data($0.id.utf8)) }
    print(transaction.author ?? "the app", "changed", notes)
}
```

Each handler gets every transaction in commit order, on the database's own serial queue, after the write returns, so it
may read and write the database. It hops to the main actor itself to touch the interface. `author` is `nil` for the
app's own changes and the server type's name for the server's.

## Sync from a context

`refresh()` syncs, then returns once the context shows everything the sync brought in. Drafts are neither saved nor
dropped: each is merged with what arrived. `refresh(_:)` reads one value you are holding as the context has it now:

```swift
try await context.refresh()
note = try context.refresh(note) ?? note
```

`failure(of:)` reads why the server last refused a value until the app changes it, such as a record too large, as the
server's own `Failure` type. The next save of that value clears it:

```swift
if let failure = try context.failure(of: note) { throw failure }
```

A `LocalDatabase` refuses nothing, so its `Failure` is `Never`.

`tag(of:)` reads the server's version of a value as it last synced, as the server's own `Tag` type, such as when it
synced, and `isPending(_:)` tells whether the server has yet to hold the value as this context shows it: a change in a
draft, saved but not yet sent, or sent but not yet accepted. Together they tell a value the server holds exactly:

```swift
let isSynced: Bool = try context.tag(of: note) != nil && !context.isPending(note)
```

A view reading either refreshes as the value is edited, saved and synced. A `LocalDatabase` keeps no tags, so its
`Tag` is `Never`, and every value it saved stays pending.

## Write from the background

`transaction(_:)` is how code without a context writes. Every change in the closure saves in one SQLite transaction
when it returns, or none of them when it throws:

```swift
try database.transaction { batch in
    batch.insert(note)                               // inserts, or replaces the stored value with this id
    batch.update(Note.self, id: id) { $0.opens += 1 }  // edits the stored value as it is now
    batch.insert([first, second], in: "work")
    try batch.insert(note, into: folder.notes)       // inserts either value when it is missing
    try batch.remove(tag, from: note.tags)
    batch.insert(id: tagID, into: noteID, at: \Note.tags)   // by ids alone, inserting no value
    batch.delete(old)                                // with its references, by its delete rules
    batch.delete(zone: "archive")
}

let note: Note? = try database.fetch(Note.self, id: id)
let recent: [Note] = try database.fetch(Note.self, sortBy: [SortDescriptor(\.created, order: .reverse)], limit: 50)
```

The id forms, `insert(id:into:at:)` and `remove(id:from:at:)`, suit an import or a seed that has only ids, such as
rows read from another database. They write the reference alone, so both values should be saved before or in the same
batch.

Delete rules run as the transaction saves, against what is saved then. Every context follows the transaction once it
commits.

### Edit what is stored with `update`

`insert` saves the value you give it, replacing what is stored. A background task that reads a value, changes it and
inserts it can therefore undo an edit the user saved in between. To change a value, use `update`, which applies the
edit to the value saved when the transaction writes, as SQL's `UPDATE … SET opens = opens + 1` does:

```swift
try database.transaction { batch in
    batch.update(Note.self, id: id) { $0.opens += 1 }
    batch.update(Note.self, where: #Predicate { $0.isDone }) { $0.isArchived = true }
    batch.update(Preferences.self, forKey: "preferences") { $0.launches += 1 }
}
```

- The edit sees the changes made earlier in the same transaction, and the value's references as saved.
- A value that is missing, deleted or unreadable is left as it is, and the edit never runs, as an `UPDATE` matching no
  row changes nothing. An edit that changes nothing writes nothing.
- The edited value is saved as `insert` saves it, so keys a newer version wrote are kept, and the change syncs.
- The edit runs while the database is held, so it must not use the database, and it must keep the value's `id`.

A context needs none of this: `save()` merges each draft onto whatever was saved since the draft opened.

## Read and write values stored under a key

A value stored under a key, as `@DataStorage` keeps one, is read and written by the context or in a transaction:

```swift
let preferences: Preferences = try context.fetch(forKey: "preferences", default: Preferences())   // observed
try context.insert(preferences, forKey: "preferences")
try context.delete(Preferences.self, forKey: "preferences")
try database.transaction { $0.update(Preferences.self, forKey: "preferences") { $0.launches += 1 } }
```

A stored value is saved at once, never drafted, as `UserDefaults` saves, so `save()`, `rollback()` and `hasChanges`
never touch it. The default is returned, not written, until a value is first stored.

## Handle errors

Every call that can fail throws `DatabaseError` as a typed error, except `transaction(_:)`, which also passes on the
closure's own errors. A `catch` can name the case:

```swift
do {
    notes = try context.fetch(Note.self, where: predicate)
} catch .unsupportedPredicate(let message) {
    notes = []
    print(message)   // names what SQLite cannot run
}
```

| Case | When |
|---|---|
| `table(code:message:)` | SQLite failed: the file could not open, the disk is full, the file is corrupt. `code` is SQLite's result code. |
| `schema(_:)` | A type cannot be stored as declared, found as the database opens, or a reference call is handed something other than a `@Reference` or `@References` property, such as a plain array. |
| `predicate(_:)` | `Predicate.evaluate` threw while a predicate ran in Swift on a context's drafts. |
| `unsupportedPredicate(_:)` | SQLite cannot run part of a predicate, named in the message. |
| `server(_:)` | The server failed, with its own error, such as a `URLError`. |
| `validation(_:)` | Values changed on their way through a server's entities, one line for each change. |
| `closed` | A server's session was used after its database was released. |

`DatabaseError` is a `LocalizedError`, so `localizedDescription` and SwiftUI's `alert(isPresented:error:actions:)`
show the message each case carries.

## Test code that uses a context

A context is `@MainActor`, so a test that uses one runs there, on an in-memory database:

```swift
@MainActor @Test func renamingSavesTheTitle() throws {
    let database = try LocalDatabase(for: Note.self, file: nil)
    let note = Note(title: "Draft")
    try database.transaction { $0.insert(note) }

    try rename(note.id, to: "Groceries", in: database.mainContext)

    #expect(try database.fetch(Note.self, id: note.id)?.title == "Groceries")
}
```
