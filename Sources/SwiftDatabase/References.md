# `@References` and `@Reference`

`@References` declares a relationship to many values, and `@Reference` a relationship to one, each with one
attribute that works in both places it is needed: on a model struct, where it describes the relationship, and in a
SwiftUI view, where it shows the related values live. The singular mirrors the plural in every part, and has its own
section below.

```swift
struct Shelf: Codable, Identifiable {
    var id: String
    @References(deleteRule: .cascade) var books: [Book]
}

struct Author: Codable, Identifiable {
    var id: Int
    @References(from: \Book.authors) var books: [Book]
}

struct ShelfBooks: View {
    @References var books: [Book]
    init(shelf: Shelf) { _books = shelf.$books }

    var body: some View {
        List($books) { book in Text(book.title) }
    }
}
```

## Public behavior

### The attribute

| Form | Meaning |
| --- | --- |
| `@References var books: [Book]` | One-sided, or answered by a `from:` on `Book`. Deleting the holder deletes only the references. |
| `@References(deleteRule: .cascade)` | Deleting the holder deletes the books too. Needs an answer on `Book` that holds one. |
| `@References(deleteRule: .deleteOrphans)` | Deleting the holder, or removing a book, deletes each book nothing else refers to. |
| `@References(from: \Book.authors)` | This property is the other side of `Book.authors`. `\Author.self` makes a property its own other side. |

The property is a single `var` of type `[Target]` with no initial value. Any other shape, such as `References<Book>`
or `Book?`, is refused with a Fix-It that writes `[Book]`. The property's `$`, `$books`, is a `References<Book>`, which
is also the type of its storage `_books`, so a view is handed the model's `$books` as its own storage.

### In a model

- `books` is always empty. A model never holds the related values, so its JSON never holds them either: a `Shelf`
  encodes as `{"id":"s1"}`.
- `$books` is a `References<Book>` that knows which property of which value it belongs to. It is empty and not
  live, but it carries the attribute's details: `$books.deleteRule` and `$books.inverse` (the `from:` name, or `nil`).
- `$books` holds no ids, only its address: the shelf's type, id and zone, and the property. A fetch reads no
  references for it, so fetching shelves costs one query, whatever they hold. A value fetched from the database gives
  `$books` the zone it came from. A value made in code names itself, and the context finds its zone: the one it holds a draft of the value in, else the
  default zone.
- Two `$books` are equal, and hash alike, when they belong to the same property of the same value in the same zone.
- Writes go through a context: `try shelf.$books.insert(book, using: context)` and
  `try shelf.$books.remove(book, using: context)`. Each returns whether it changed anything. A book the context has
  none of is inserted with its reference, and so is the shelf.
- Reads and writes outside a view name the property itself, as the table below shows.

### Named by the property

A call takes the property as it reads, `shelf.books`, through an `@autoclosure`. It runs the closure once, while the
getter the macro writes reports the property's address, as Observation learns what a view reads, and never uses the
empty array it returns. So `shelf.books` is type checked, autocompletes, and names the property, with no `$`.

| Call | What it does |
| --- | --- |
| `try context.fetch(shelf.books)` | The shelf's books, drafts included. `Database` has the same, saved values only. |
| `try context.fetchCount(shelf.books)` | How many, without decoding any. |
| `try context.insert(book, into: shelf.books)` | Adds a reference, as `$books.insert(_:using:)` does, inserting either value the context has none of. |
| `try context.remove(book, from: shelf.books)` | Removes a reference, as `$books.remove(_:using:)` does. |
| `try batch.insert(book, into: shelf.books)`, `try batch.remove(book, from: shelf.books)` | The same in a transaction, checking `.deleteOrphans` when it ends. Each takes `in:` for the zone. |
| `try context.fetch(\Author.books, of: 1)` | The author's books by its id alone, drafts included, without fetching the author. `Database` has the same. |
| `batch.insert(id: "b1", into: "s1", at: \Shelf.books)`, `batch.remove(id:from:at:)` | Adds or removes a reference by ids alone, inserting no value, for an import or a seed. |

Each throws `DatabaseError.schema` when the closure reads no such property, as a plain array or a copy of one does,
when it reads past one, as `shelf.books.first` does, or when it reads two. A holder written inside the closure,
`context.fetch(context.fetch(book.shelf)!.books)`, is read there, and what it throws is passed on.

### Removing and the delete rule

The delete rule says what happens to a target when its holder lets go of it. Deleting the holder lets go of every
target, as the table above says. Removing a reference lets go of one, and only `.deleteOrphans` acts on it: when the
context saves, or the batch's transaction ends, each target a `.deleteOrphans` property let go of is deleted, by its
own rules, if nothing holds it then. Checking at the save, not at the call, is what makes a move safe: a book removed
from one shelf and added to another within one save is never an orphan. `.cascade` acts only on deleting the holder,
since every move would otherwise delete the value partway through, as JPA keeps `orphanRemoval` apart from cascade.
`.nullify` keeps both values.

### In a predicate

A predicate reads a property's references as the values they point at:

```swift
#Predicate<Book> { $0.authors.contains { $0.id == authorID } }
#Predicate<Book> { $0.authors.isEmpty }
#Predicate<Book> { $0.authors.count > 2 }
```

Each runs in SQLite as an indexed subquery on the references table, so it combines with the rest of a predicate and works in `@Records(where:)`. A test of the id alone reads only the
references, not the authors' rows. `count` and `isEmpty` count references, so a reference to an author that is gone
still counts, where a view's `count` leaves it out.

A predicate also tests the related values themselves, read from their own rows:

```swift
#Predicate<Book> { $0.tags.contains { $0.name == "Rock" } }
#Predicate<Book> { $0.tags.allSatisfy { $0.name == "Rock" } }   // true for a book with no tags, as in Swift
#Predicate<Book> { $0.tags.contains(rock) }                      // by id, for an Equatable Tag
```

The test reads any stored property of the value, but not its own relationships, which throws
`unsupportedPredicate`. `contains(_:)` compares ids only, as the database tells values apart, so a tag renamed in code
still matches its saved self. A reference to a value that is gone neither meets nor fails a test. In a context, drafts
of the related type count, and a view showing the query refreshes when a property the test reads changes.

### In a view

- The view declares the same attribute, bare: `@References var books: [Book]`, and is handed the model's
  relationships with `_books = shelf.$books`.
- With a `database` or `databaseContext` modifier above it, `books` is every book the shelf has, as the context has
  them now, drafts included, in the order they were added. `$books` is the same values as a `RandomAccessCollection`,
  so `ForEach($books)` and `List($books)` work directly.
- `$books.isLive` is `true` when a context is present. Without one, as in a preview without the modifier, the
  collection is empty and `isLive` is `false`.
- `$books.insert(book)` and `$books.remove(book)` write through the environment's context and return whether they
  changed anything. Without a context they change nothing and report an Xcode runtime warning. The `using:` forms work
  here too.
- `count` is the number of values there are to show. A reference whose value is missing, because it was deleted on
  another device and not cleaned up yet or because sync delivered the reference first, is left out.
- `ForEach($books) { $book in }` and `List($books) { $book in }` hand each row a `Binding<Book>`.
  `TextField("Title", text: $book.title)` edits the book itself as a draft, with autosave and undo as for any draft.
  Each binding finds its book by id, never by position, so rows stay right while books are added or removed. A book
  the property no longer holds reads as last seen. An edit that changes the id changes nothing, which is a runtime
  warning: which books the shelf holds changes only through `insert` and `remove`. `References` itself stays a
  read-only collection, not a `MutableCollection`.
- All values load at once, with no paging. A very large one-to-many list, such as every track in a genre, is better
  read with `@Records(where:)`.

## How it works

### What the macro writes

For `@References(deleteRule: .cascade) var books: [Book]` inside `Shelf`:

```swift
var books: [Book] { get { _books.wrappedValue } }

private var _books = References<Book>()
private var _relationship_books = _RelationshipStorage<_Relationship_books>()
private enum _Relationship_books: _RelationshipDescription {
    typealias Holder = Shelf
    typealias Target = Book
    static var name: String { "books" }
    static var isMany: Bool { true }
    static var deleteRule: Relationship.DeleteRule { .cascade }
    static var source: String? { nil }
}

var $books: References<Book> { _books.held(by: self, from: _relationship_books) }
```

The same code is written in a model and in a view. `$books` is as visible as the property.

### Two stored properties, two jobs

- `_books: References<Book>` is the live storage. A view assigns it, and SwiftUI installs it because it is a stored
  `DynamicProperty`. In a model it stays empty.
- `_relationship_books: _RelationshipStorage<_Relationship_books>` is the marker. Its type carries the description, so the database learns the rule and the inverse from the type before any value exists,
  which it needs to build the schema and to cascade a delete that arrives from sync at launch. Decoding gives it the
  holder's id and zone from the decoder's `userInfo`, and no references.

Both are left out of the JSON by `KeyedEncodingContainer`/`KeyedDecodingContainer` overloads that write and read
nothing. The marker is read as optional first, so recording a schema sees its annotations. The schema records it as
`"_relationship_books": {"x-delete-rule": "cascade", "x-reference": "Shelf.books: References<Book>"}`. Pairing,
cascade, `deleteOrphans`, validation and sync read the `x-reference` text, which is the same text the kinds this
replaced wrote, so stored files and servers see no change. The property name comes from that text, not from the schema
key.

No fetch reads references, and no value hears of a reference added or removed, since no value holds any. A query
follows references only when its predicate tests one.

### `$books` chooses by the holder's type

`References.held(by:from:)` has two overloads, and the compiler picks one where the macro's code is compiled:

- `Holder: Encodable & Identifiable & Sendable` (a model) builds relationships from the marker's address, held by the
  model itself, with the description's `deleteRule` and `source`.
- `Holder: View` returns `_books` as the view was handed it.

No type is both, and a type that were would be ambiguous at compile time rather than wrong at run time.

### Reading in a view

`References` conforms to `DynamicProperty` (with SwiftUI only) and keeps:

- `@Environment(\.recordsContext)`, the context the `database` modifier puts in the environment,
- `@State` `LastRead<Book>`, the same cache `@Records` keeps, which lives as long as the view.

Before each body, `update()` asks `LastRead` to bring the values up to date: the ones read last, with each changed
value read again, while the property's references are unchanged, or else everything afresh with one query for the
references and one batched query for their values. While the body runs, `wrappedValue`, `endIndex` and the subscript
read what `LastRead` holds and register keyed observation: the list's dependencies on every read, and a value's own
dependency when that value is read. A reference added or removed refreshes the list, and an edit to one book refreshes
only the views that read that book.

### Key paths and predicates

The getter the macro writes, `get { $books.wrappedValue }`, reports `$books`'s address to a task-local
`Relationship.Address.Reading` while one is set, with the type it returns, `[Book]` or `Shelf?`.
`Relationship.Address.reported(by:)` sets one, runs the read, and checks that exactly one property reported, of the
type the read returns. A `\Book.authors` key path cannot be found in the JSON, which never holds the property, so
`relationshipEnd()` reads it the same way on Versioning's placeholder value and keeps the answer per key path. The
id-only reads and writes combine that with the id to make a `Relationship.Reference.Path`, the address each end of a
reference row has: one indexed read of the holder's references, then its targets.

In a predicate, `$0.authors` is found by `relationshipEnd()` too: a key path whose value is an array or optional of
`Identifiable` values is read on the placeholder, and a stored one reports nothing, so it is read as stored. The type
and name it gives are checked against the pairings: `isEmpty`, `count`, `contains(author)` and
`contains { $0.id == x }` read the references table alone. `$0.shelf?.id == x`, `$0.shelf == shelf` and
`$0.shelf == nil` read the `@Reference`'s references the same way.

`$0.shelf?.name` reads the value the book holds, as a correlated subquery: the newest live reference from the book at
`shelf`, joined to the shelf's row, `NULL` when there is none, as optional chaining gives `nil`.

Any other test on the values, `$0.tags.contains { … }`, reads their rows. The values meeting the test are
selected from their own rows first, `SELECT t0.id FROM "values" AS t0 WHERE t0.type = 'Tag' AND …`, then the holders
of references to them, from the far end's index, so every book is found at once rather than tested one by one.
`allSatisfy` is the books holding no tag that fails the test. A context writes the drafts of each type a type's
relationships hold into its query's savepoint, since the test reads them.

### Writing

`insert` and `remove` read the property's current values through the context, then hand the context a one-element
`CollectionDifference`. The context writes the reference row as a draft in the holder's zone,
replaces the old one on a side that holds one, and inserts a value it has none of.

### Bindings

The `ForEach` initializer observes which values there are (the list's membership stamp), lays out rows by id, and
builds each row a binding with the private `binding(to:)`. Its getter looks the id up in the values `update()` read and
observes only that value's stamp, so an edit refreshes its row alone. Its setter checks the id, then calls
`context.insert(_:zone:)` in the zone of the holder. The `List` initializer wraps the same `ForEach`.

### Equality, hashing and concurrency

`References` compares and hashes its address alone, so a `Hashable` model stays `Hashable` and two lists from
different values differ. It is `Sendable`, and decoding and merging happen off the main actor. Its SwiftUI parts
are touched only on the main actor, inside `MainActor.assumeIsolated`.

## `@Reference`: one value

```swift
struct Book: Codable, Identifiable {
    var id: String
    @Reference(from: \Shelf.books) var shelf: Shelf?
    @Reference(deleteRule: .deleteOrphans) var cover: Cover?
}

struct BookShelf: View {
    @Reference var shelf: Shelf?
    init(book: Book) { _shelf = book.$shelf }

    var body: some View {
        Picker("Shelf", selection: $shelf.binding) {
            Text("None").tag(Shelf?.none)
            ForEach(shelves) { Text($0.name).tag(Optional($0)) }
        }
    }
}
```

- The property is a single `var` of type `Target?`. Any other shape is refused with a Fix-It that writes `Shelf?`.
- `shelf` is always `nil` in a model, as `books` is empty. In a view handed `book.$shelf` with a context, it is the
  shelf, live.
- `$shelf` is a `Reference<Shelf>`, the singular `References`, and the type of its storage `_shelf`. It carries `id: Shelf.ID?` (the shelf's id in a view, `nil` in a model,
  which holds no id), `deleteRule`, `inverse` and `isLive`.
- `$shelf.insert(_:)` points the book at another shelf, replacing the reference, and `$shelf.remove()` drops it, as does `$shelf.remove(shelf)`, but only while the book holds that shelf. Both
  use the environment's context, warn without one, and return whether they changed anything. `insert(_:using:)`,
  `remove(using:)` and `remove(_:using:)` take a context and work anywhere. The shelf let go of follows the rule, as for the plural.
- `$shelf.binding` is a `Binding<Shelf?>` for a `Picker` or a detail view. Setting a value with the same id drafts an
  edit of the shelf itself, another id points the book at it, and `nil` removes the reference. It never deletes.
- Reads and writes name the property, as for the plural: `context.fetch(book.shelf)` gives `Shelf?`, and
  `context.insert(shelf, into: book.shelf)` points the book at another shelf, replacing the reference.
  `context.remove(shelf, from: book.shelf)`, the batch forms, and the id forms `context.fetch(\Book.shelf, of: "b1")`
  and `batch.insert(id:into:at: \Book.shelf)` work the same way.
- Predicates: `$0.shelf == nil`, `$0.shelf == shelf` (by id), `$0.shelf?.id == shelfID`, and the shelf's own stored
  properties, `$0.shelf?.name == "Jazz"`.
- The macro writes what `@References` writes, with `Reference<Shelf>` as the storage and `isMany` `false`.

## Not yet

- **Predicates through a related value's relationships**, such as `$0.tags.contains { $0.books.isEmpty }`.
