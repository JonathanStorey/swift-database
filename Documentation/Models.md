# Modeling data

Declare the values your app stores as plain structs, relate them with references, and choose how each property
behaves as versions and devices change it.

## Overview

A model is a `Codable` struct that is `Identifiable`, with a `Codable` id. Nothing else is required: no base class, no
macro on the type, no schema file. The database reads the type's shape from its `Codable` conformance as it opens, and
stores each value as a JSON object.

Property wrappers cover what plain properties cannot:

| You need to | Use |
|---|---|
| Keep a large file, such as a photo, out of the value's JSON | `@Asset` |
| Make a large list that filters or sorts by a property read only what it shows | `@Indexed` |
| Point at one other value, such as a note's folder | `@Reference` |
| Point at a list of other values, such as a note's tags | `@References` |
| Store one value under a key, such as the app's preferences | `@DataStorage`, in a view |

Protocols on a property's type cover the rest: `Mergeable` settles conflicts its own way, and `JSONDefaultable` fills
a property an older version never wrote.

## Why structs

A struct is a value, and values make the hard parts of a database app simple:

- **An edit is a copy.** A view edits its own copy in `@State`, and nothing else sees the change until the copy is
  handed to a context with `insert(_:)`. Cancel has nothing to undo, since the stored value never changed.
- **A value crosses threads freely.** A struct of `Sendable` properties is `Sendable`, so a background task can read,
  change and save values without an actor, a context per thread or an object id.
- **What you declare is what syncs.** The `Codable` conformance is the stored form, so there is no second schema to
  keep in step, and two values are equal exactly when their stored properties are.
- **Every change can merge.** Because a value is data, the database keeps the version each change started from and
  merges changes key by key, rather than tracking objects.

The trade is that a copy never updates itself. A value read from the database is the value as it was when it was
read. To see changes made elsewhere, read it again: with `context.fetch` in code, or with `@Record`,
`@Records`, `@References` or a `Binding` from `ForEach($notes)` in a view, which read again on their own. A child view
given `let note: Note` shows that copy until its parent hands it a new one.

## Declare a type

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    var body: String = ""
    var isArchived: Bool = false
    var created: Date = .now
}
```

Each value is stored as a JSON object with sorted keys and no `null` fields, under its address: the type's bare name,
its `id` and its zone, such as `{"id":"5C1A…","type":"Note"}`. Every stored property is part of the value. The type
must encode as a JSON object, which every struct with synthesized `Codable` does.

Register each type when the database opens, as [Register your types](Setup.md#register-your-types) describes.

### What a stored type can hold

As the database opens, it describes each type by running the type's own `init(from:)` against a decoder that records
what it asks for. That covers most model code as written:

- `String`, `Bool`, every integer and floating-point type, `Decimal`, `Date`, `Data`, `URL` and `UUID`.
- Optionals, arrays, sets, and dictionaries keyed by `String`, `Int` or a `CodingKeyRepresentable` type.
- Nested `Codable` structs, and a type that holds itself through an optional or a collection, such as a tree.
- Enums that conform to `CaseIterable`, with or without raw values or associated values.
- Arrays read by position, such as `ClosedRange` and `CGPoint`.
- Custom `CodingKeys`, which name the stored keys.

An enum is a closed set of values, so the database describes it by its cases, and it must conform to `CaseIterable`. A
raw-value enum lists its cases for free. An enum with associated values lists one value of each case, with any payloads,
and the database learns each case's name and payload from them:

```swift
enum Shape: Codable, CaseIterable {
    case circle(radius: Double)
    case square(side: Double)

    static var allCases: [Shape] { [.circle(radius: 0), .square(side: 0)] }
}
```

A change of case merges as one value: when both sides change it to different cases, the conflict is settled whole. When
both keep the same case, its payload merges key by key.

Without `CaseIterable`, the database refuses to open with `DatabaseError.schema`, naming the type and the fix, even when
the enum conforms to `JSONDefaultable`. `JSONDefaultable` still stands in for a type whose `init(from:)` rejects an empty
value, such as a wrapper that throws on an empty string. A dictionary keyed by anything but `String`, `Int` or a
`CodingKeyRepresentable` type, such as `[UUID: String]`, also refuses, since `JSONEncoder` writes it as an array of keys
and values. Key it by `String`, or store an array of `Identifiable` elements, which also merges element by element.

> [!IMPORTANT]
> The database cannot find where a value it described by its default is stored, so a predicate that reads it throws
> `DatabaseError.unsupportedPredicate`, and a sort by it runs in Swift.

The JSON is what a default `JSONEncoder()` writes: dates as seconds since 2001, and keys as declared. Encoder strategies,
such as `.convertToSnakeCase`, play no part.

## Choose an id

The `id` decides which values are the same value, on every device. Any `Codable`, `Hashable` and `Sendable` type works:
`UUID`, `String`, `Int` or a struct of them.

- **A `UUID`** suits what the user makes many of, such as notes. Two notes made on two devices are two notes.
- **An id derived from the value** suits what should exist once. Two devices that each make a "Work" tag make the same
  tag, which merges, rather than two tags with one name:

```swift
struct Tag: Codable, Identifiable {
    var id: String   // the name as first given, lowercased: one "Work" tag on every device
    var name: String

    init(name: String) {
        id = name.lowercased()
        self.name = name
    }
}
```

- **A `Date`**, the moment the value was made, suits what the user makes in order, such as entries in a log. It is
  unique in practice, since two devices would have to make one in the same fraction of a microsecond, and it doubles
  as when the value was made, so `SortDescriptor(\.id)` lists values in the order they were made:

```swift
struct Entry: Codable, Identifiable {
    var id: Date = .now   // when it was made, and its place in the log
    var text: String = ""
}
```

- **An `Int`** suits ids something else hands out, such as a server that numbers records, or an app that only ever
  runs on one device. Counting up from the highest id on each device makes two devices hand out the same number to
  two different values, which then merge into one, so pick a `UUID` or a `Date` instead.

An id is permanent, and never reassigned. Renaming the tag later changes `name` and keeps `id`, so every reference to
it stays. Setting a value's id is not an edit: the value under the new id is a new value, and the old one stays under
the old id with every reference it had, so to change one, delete the old value and insert the new one, relating again
what the old one held.

To have the compiler refuse an assignment, declare the id with `let` and give its default in an `init`. A `let` with
an initial value, such as `let id = UUID()`, is never decoded, so every fetched value would get a new id:

```swift
struct Note: Codable, Identifiable {
    let id: UUID          // not `let id = UUID()`, which Codable skips
    var title: String

    init(id: UUID = UUID(), title: String = "") {
        self.id = id
        self.title = title
    }
}
```

A query without `sortBy:` lists values by their ids: an `Int` or a `Date` id in numeric order, and any other id in the
order of its JSON text, which is stable but not meaningful, so name a `sortBy:` whenever the order matters.

## Add a property in a later version

Older versions saved values without the new property's key. As a value is read, a missing key is filled with its
type's empty value: `nil`, `false`, `0`, `""`, `[]` or `[:]`. A property type that conforms to `JSONDefaultable`
supplies its own:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    var priority: Priority = .normal   // added in version 2
    var due: Date? = nil              // added in version 2
}

enum Priority: String, Codable, CaseIterable, JSONDefaultable {
    case low, normal, high
    static var defaultValue: Priority { .normal }
}
```

> [!IMPORTANT]
> A value whose missing key nothing fills is read as missing, so every value saved before the property existed
> disappears from queries. That is any non-optional property of a type without an empty value and without
> `JSONDefaultable`, such as a `Date`, a `UUID` or your own enum. The default written in the declaration does not help,
> because synthesized `Decodable` never reads it. Make such a property optional, or give its type `JSONDefaultable`.

The same rules cover the other changes a type goes through:

- **Removing a property** leaves its key in every saved value, where it does no harm. An older version that still
  declares it keeps reading it.
- **Renaming a property** is a removal and an addition. The new property starts empty in every saved value.
- **Changing a property's type**, such as `Int` to `String`, leaves every saved value unreadable to the new type, so
  those values read as missing. Add a property with a new name instead.

Each version keeps what it cannot read. When a newer version saves a key an older one does not declare, the older
version keeps that key through its own saves, so it never erases the newer version's data.

A type's name and its id's type are part of every stored row's key, so neither changes by itself:

- **Renaming a type**, such as `Note` to `Memo`, names different rows. The renamed version sees none of the old
  values, which stay in the file, and keep syncing, as an unregistered type's.
- **Changing an id's type**, such as `Int` to `UUID`, does the same.

Keep a stored type's name with a nested `typealias` or a module of its own if the Swift name must change. When the
stored shape itself must change, keep the old type registered, read its values, insert each as the new type, and
delete the old ones in one transaction, as a migration the app writes.

## Merge a property your own way

When two devices change one property, the one saved later wins. A type that knows better, such as a
counter that should add both devices' increments, conforms to `Mergeable`, and the database uses its merge wherever it
appears, at any depth:

```swift
/// How often the note was opened, which adds the opens from every device.
struct Opens: RawRepresentable, Codable, Mergeable {
    var rawValue: Int
    func merging(with theirs: Opens, from base: Opens) throws(MergeConflict) -> Opens {
        try merging(with: theirs, from: base, using: .rawValue(.sum()))
    }
}
```

[How changes merge](Merging.md) lists what each kind of property does without a conformance, the strategies Versioning
provides, and what to consider when writing your own.

## Store a large file beside a value

`@Asset` keeps a file beside the value rather than inside its JSON, as `@Attribute(.externalStorage)` does in SwiftData:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    @Asset var attachment: Data? = nil
    @Asset var drawing: Drawing? = nil
}

struct Drawing: RawRepresentable, Mergeable {
    var rawValue: Data
    func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing { … }
}

note.attachment = bytes      // writes the bytes to a temporary file
note.$attachment = fileURL   // or points at a file you own
```

The property reads as `Data`, or as your own `RawRepresentable` type whose raw value is `Data`, and its projected value
is the file's URL. Reading maps the file into memory, so its bytes are paged in only as they are used, and a missing
file reads as `nil`. Setting the value writes a temporary file named for its bytes. Saving copies the file into
`<file>.assets` beside the database before the save takes the database's lock, so a large file holds up no other read
or write. A file no value names any more is deleted by the save that let go of it, unless a context's undo can still
bring the value back, in which case it goes once the context rolls back or is released, or at the next launch.

Only a top-level property can be an asset, since a server sends each one as a file of its own. Two assets are equal
when they name the same file. When two devices change one asset, a `Mergeable` value type merges the bytes, and any
other two different files conflict, and the later one wins.

## Keep a value out of the database

Every stored property is saved, so there is no `@Transient`. A value is edited as a draft that is stored as JSON and
read back, so a property kept only in memory would be gone after every keystroke. Keep what is derived from the value,
such as a word count, in a computed property, and what a view makes from it, such as a thumbnail, in the view's own
`@State`:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var body: String = ""
    var wordCount: Int { body.split(separator: " ").count }   // computed, so never stored
}
```

## Index what a large list filters and sorts by

`@Indexed` gives a property an index, as `#Index` does in SwiftData, so a query that filters or sorts by it reads only
the values it needs rather than every value of the type:

```swift
struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    @Indexed var title: String = ""
    @Indexed var modified: Date = .now
    @Indexed var isArchived: Bool = false
}

@Records(where: #Predicate { !$0.isArchived }, sortBy: [SortDescriptor(\.modified, order: .reverse)], batchSize: 50)
private var notes: [Note]
```

An index serves `==`, `<`, `<=`, `>`, `>=` and a range's `contains` written at the top of a predicate or joined there
by `&&`, and a sort whose first descriptor is the property, which then reads each batch in order instead of sorting
every value. Text sorts with `.localizedStandard` unless the descriptor names another comparator, and Apple platforms
keep a second index of each `String` in that order, made again when the device's language or system changes. A struct
is indexed as a whole, which serves `==` on the whole struct, and a property inside a struct can have its own index.

The JSON stays exactly as the bare property writes it, so adding or removing `@Indexed` changes nothing stored or
synced, and the database makes or drops the index as it opens. Each index makes every write of its type a little
slower, so index what a large list filters or sorts by, not everything.

An index serves a property with many distinct values, such as a date or a title. SQLite judges an index by how many
rows each value has on average, so a `Bool` that is true for a few values out of thousands still averages half the
table, and SQLite reads every value instead. Find the rare few another way, such as through a `@References` property
on a value that holds them, whose reference rows are indexed.

References need no index of yours. The database's reference rows declare both their ends `@Indexed`, like any other
type, so `$0.tags.contains { $0.id == tag }` and `$0.folder?.id == folder` read every value that holds that tag or
folder at once.

> [!IMPORTANT]
> `Database.init` throws `DatabaseError.schema` for `@Indexed` on a list or a dictionary, or on a property inside one,
> since no index can serve or reach it.

## Relate values

`@Reference` points at one value, and `@References` at a list of them. The property is declared with its target's own
type, `Folder?` or `[Tag]`, exactly as a view reads it:

```swift
struct Folder: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String = ""
    @References(deleteRule: .cascade) var notes: [Note]
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    @Reference(from: \Folder.notes) var folder: Folder?            // answers Folder.notes
    @References(deleteRule: .deleteOrphans) var tags: [Tag]       // answered by Tag.notes
    @References var related: [Note]                               // answered by nothing
}

struct Tag: Codable, Identifiable {
    var id: String
    var name: String
    @References(from: \Note.tags) var notes: [Note]
}
```

A reference is **one-sided** unless a property on its target answers it with `from:`. A one-sided reference, such as
`Note.related`, is invisible from its target. A **two-sided** reference, or relationship, is one the target answers,
and the two shapes decide its kind:

| This side | The answer | Kind | Example |
|---|---|---|---|
| `@References` | `@Reference(from:)` | one-to-many | a folder's notes |
| `@Reference` | `@Reference(from:)` | one-to-one | a person's passport |
| `@References` | `@References(from:)` | many-to-many | notes and tags |
| `@References` on a type pointing at itself | `from: \Contact.self` | the property answers itself | friends |

Each property has a `$` twin, `note.$folder` of type `Reference<Folder>` and `note.$tags` of type `References<Tag>`,
that says where the references are: which property of which value, in which zone. That is all a model holds. In a
model, `note.folder` is always `nil` and `note.tags` always empty, fetched or not, since a reference is a stored row of
its own and never part of the value. A context or a view reads the targets, named by the property itself.

The macros keep each property in `private` storage with a default, so a new value starts with no references. That
private storage makes Swift's memberwise initializer `fileprivate`, usable only in the type's own file, so a type with
references writes its own `init`, leaving them out:

```swift
struct Note: Codable, Identifiable {
    var id: UUID
    var title: String
    @Reference(from: \Folder.notes) var folder: Folder?
    @References var tags: [Tag]

    init(id: UUID = UUID(), title: String = "") {
        self.id = id
        self.title = title
    }
}
```

### Read references

A context reads a property's targets by naming the property, with its drafts, in the order they were added:

```swift
let folder: Folder? = try context.fetch(note.folder)
let tags: [Tag] = try context.fetch(note.tags)
let count: Int = try context.fetchCount(note.tags)                      // without decoding any tag
```

`note.tags` is always empty in a model, so the call never reads its values. It takes the property as an
`@autoclosure` and reads it once to learn which property of which note it is, as Observation learns what a view
reads. A plain array, or a read past the property such as `note.tags.first`, holds no references and throws
`DatabaseError.schema`.

The database reads saved references the same way: `try database.fetch(note.tags)`.

In a view, the same attribute reads them and refreshes as they change, as
[Show a value's references](SwiftUI.md#show-a-values-references) describes.

A query tests references through the same property, in SQLite, without reading any value's targets:

```swift
#Predicate<Note> { $0.tags.contains { $0.id == tagID } }      // holds this tag
#Predicate<Note> { $0.tags.contains { $0.name == "Rock" } }   // holds a tag named Rock
#Predicate<Note> { $0.tags.isEmpty }                         // or .count, .allSatisfy, .contains(tag)
#Predicate<Note> { $0.folder?.id == folderID }               // in this folder, or $0.folder == nil for none
#Predicate<Note> { $0.folder?.name == "Work" }               // in a folder named Work
```

### Change references

A context, a view's `$` twin or a batch adds and removes references, from either side:

```swift
try context.insert(note, into: folder.notes)    // or: try context.insert(folder, into: note.folder)
try context.insert(tag, into: note.tags)         // inserts the tag too, if it is new
try context.remove(tag, from: note.tags)         // both values stay
try note.$tags.insert(tag, using: context)       // the same, asked of the property's $ twin
try database.transaction { try $0.insert(tag, into: note.tags) }   // the same, saved at once
```

Each change keeps the relationship's kind. Putting a note in a folder takes it out of its old one, since a note holds
one folder. Adding a value the context has none of, being new or deleted elsewhere, inserts it as given.

Relating saves a value only when the context or the database has none of it, so an edit to a saved value made just
before relating it is not saved by relating. Insert the edited value first:

```swift
note.title = "Groceries"
context.insert(note)                          // saves the new title
try context.insert(tag, into: note.tags)      // saves only the reference
```

Both values live in the source's zone, since references never cross zones. Relating a tag fetched from `Zone.default`
to a note in `"Work"` inserts a copy of the tag in `"Work"`, and the two copies then change apart. A debug build warns
when it does. Fetch the target from the source's zone, or insert it there on purpose with `insert(_:in:)`.

A reference's place in its list is the moment it was added. Removing one and adding it again moves it to the end, and
there is no `move`, since one timestamp orders both sides of a many-to-many relationship. An order the user chooses,
such as a playlist dragged into a new order, belongs in a property of the target, such as a `position`, which the view
sorts by.

### Delete related values

`deleteRule` says what deleting the source does to its targets. Only the side without `from:` has one:

| Rule | Deleting the source |
|---|---|
| `.nullify`, the default | Deletes its references. The targets stay. |
| `.cascade` | Deletes its targets too, each by its own rules. Only a reference whose answer holds one can cascade, such as `Folder.notes`, so each target belongs to this source alone. |
| `.deleteOrphans` | Deletes each target nothing else still refers to, such as a tag no other note holds. Any reference can have it. |

A relationship counts from either side, so a tag stays while any note holds it. A one-sided reference counts only for
its target, so a value's own one-sided references never keep it alive. Removing a reference never deletes a target,
whatever the rule.

### How references sync

Each reference is stored and synced as its own row, never inside its source's JSON. That has consequences worth
knowing:

- **Different references never conflict.** Two devices that add different tags to one note both keep theirs.
- **The same reference is one reference.** Two devices that add one tag to one note make one reference.
- **The later choice wins a to-one property.** When two devices put one note in different folders, every device keeps
  the later folder.
- **References never cross zones.** A reference lives in its source's zone, so both values must be there too.
- **A reference by ids alone needs its values in the same transaction.** `batch.insert(id:into:at:)` writes a
  reference without either value, for an import that has only ids. A value neither saved before nor in the same
  transaction makes the transaction drop that reference, with a runtime warning, so insert the values and their
  references together. A reference a server delivers before its value waits, and a sync deletes it if the value never
  comes.

## Store one value under a key

Some values exist once per app or per zone rather than once per id, such as preferences or a team's settings. Any
registered `Codable` type can be stored under a key, which stands in for the id:

```swift
struct Preferences: Codable {
    var isCompact: Bool = false
    var sortOrder: SortOrder = .title
}
```

A view reads and writes it with `@DataStorage("preferences")`, and code uses `fetch(forKey:default:)` and
`Batch.insert(_:forKey:)`. A stored value is apart from every value of its type a query reads. It may hold `@Asset`
properties and one-sided references, which need the type to be `Identifiable`, though its `id` names nothing.
[Keep settings that sync](SwiftUI.md#keep-settings-that-sync) covers why a key is the right tool for these values.
