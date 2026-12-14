# `@Relationships` and `@Relationship`

`@Relationships` declares a relationship to many values, and `@Relationship` a relationship to one, each with one
attribute that works in both places it is needed: on a model struct, where it describes the relationship, and in a
SwiftUI view, where it shows the related values live. The singular mirrors the plural in every part, and has its own
section below.

```swift
struct Shelf: Codable, Identifiable {
    var id: String
    @Relationships(deleteRule: .cascade) var books: [Book]
}

struct Author: Codable, Identifiable {
    var id: Int
    @Relationships(from: \Book.authors) var books: [Book]
}

struct ShelfBooks: View {
    @Relationships var books: [Book]
    init(shelf: Shelf) { _books = shelf.$books }

    var body: some View {
        List($books) { book in Text(book.title) }
    }
}
```

It sits beside `@Reference` and `@References`, which stay as they are. All four pair with each other, so
`@Relationship(from: \Shelf.books) var shelf: Shelf?` and `@Reference(from: \Shelf.books) var shelf: Reference<Shelf>`
both answer a `@Relationships` property.

## Public behavior

### The attribute

| Form | Meaning |
| --- | --- |
| `@Relationships var books: [Book]` | One-sided, or answered by a `from:` on `Book`. Deleting the holder deletes only the references. |
| `@Relationships(deleteRule: .cascade)` | Deleting the holder deletes the books too. Needs an answer on `Book` that holds one. |
| `@Relationships(deleteRule: .deleteOrphans)` | Deleting the holder, or removing a book, deletes each book nothing else refers to. |
| `@Relationships(from: \Book.authors)` | This property is the other side of `Book.authors`. `\Author.self` makes a property its own other side. |

The property is a single `var` of type `[Target]` with no initial value. Any other shape, such as `References<Book>`
or `Book?`, is refused with a Fix-It that writes `[Book]`.

### In a model

- `books` is always empty. A model never holds the related values, so its JSON never holds them either: a `Shelf`
  encodes as `{"id":"s1"}`.
- `$books` is a `Relationships<Book>` that knows which property of which value it belongs to. It is empty and not
  live, but it carries the attribute's details: `$books.deleteRule` and `$books.inverse` (the `from:` name, or `nil`).
- `$books` holds no ids, only its address: the shelf's type, id and zone, and the property. A fetch reads no
  references for it, so fetching shelves costs one query, whatever they hold. A value fetched from the database gives
  `$books` the zone it came from. A value made in code names itself, and the context finds its zone as it does for
  `@References`.
- Two `$books` are equal, and hash alike, when they belong to the same property of the same value in the same zone.
- Writes go through a context: `try shelf.$books.insert(book, using: context)` and
  `try shelf.$books.remove(book, using: context)`. Each returns whether it changed anything. A book the context has
  none of is inserted with its reference, and so is the shelf.
- Reads go through a context too: `try context.fetch(shelf.$books)` gives `[Book]`, drafts included.

### Without the holder: key paths and ids

| Call | What it does |
| --- | --- |
| `try context.fetch(\Author.$books, of: 1)` | The author's books, drafts included, without fetching the author. `Database` has the same. |
| `try context.insert(book, into: shelf, at: \.$books)` | Adds a reference, as `insert(_:using:)` does. |
| `try context.remove(book, from: shelf, at: \.$books)` | Removes a reference, as `remove(_:using:)` does. |
| `batch.insert(book, into: shelf, at: \.$books)` | Adds a reference in a transaction, inserting either value the database has none of. |
| `batch.insert(id: "b1", into: "s1", at: \Shelf.$books)` | Adds a reference by ids alone, inserting no value, for an import or a seed. |
| `batch.remove(book, from: shelf, at: \.$books)`, `batch.remove(id:from:at:)` | Remove a reference, as `remove(_:using:)` does, checking `.deleteOrphans` when the transaction ends. |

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
#Predicate<Book> { $0.$authors.contains { $0.id == authorID } }
#Predicate<Book> { $0.$authors.isEmpty }
#Predicate<Book> { $0.$authors.count > 2 }
```

Each runs in SQLite as the same indexed subquery on the references table that `@References` predicates use, so it
combines with the rest of a predicate and works in `@Records(where:)`. A test of the id alone reads only the
references, not the authors' rows. `count` and `isEmpty` count references, so a reference to an author that is gone
still counts, where a view's `count` leaves it out.

A predicate also tests the related values themselves, read from their own rows:

```swift
#Predicate<Book> { $0.$tags.contains { $0.name == "Rock" } }
#Predicate<Book> { $0.$tags.allSatisfy { $0.name == "Rock" } }   // true for a book with no tags, as in Swift
#Predicate<Book> { $0.$tags.contains(rock) }                      // by id, for an Equatable Tag
```

The test reads any stored property of the value, but not its own relationships, which throws
`unsupportedPredicate`. `contains(_:)` compares ids only, as the database tells values apart, so a tag renamed in code
still matches its saved self. A reference to a value that is gone neither meets nor fails a test. In a context, drafts
of the related type count, and a view showing the query refreshes when a property the test reads changes.

### In a view

- The view declares the same attribute, bare: `@Relationships var books: [Book]`, and is handed the model's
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
  warning: which books the shelf holds changes only through `insert` and `remove`. `Relationships` itself stays a
  read-only collection, not a `MutableCollection`.
- All values load at once, with no paging. A very large one-to-many list, such as every track in a genre, is better
  read with `@Records(where:)`.

## How it works

### What the macro writes

For `@Relationships(deleteRule: .cascade) var books: [Book]` inside `Shelf`:

```swift
var books: [Book] { get { _books.wrappedValue } }

private var _books = Relationships<Book>()
private var _relationship_books = _RelationshipStorage<_Relationship_books>()
private enum _Relationship_books: _RelationshipDescription {
    typealias Holder = Shelf
    typealias Target = Book
    static var name: String { "books" }
    static var isMany: Bool { true }
    static var deleteRule: Relationship.DeleteRule { .cascade }
    static var source: String? { nil }
}

var $books: Relationships<Book> { _books.held(by: self, from: _relationship_books) }
```

The same code is written in a model and in a view. `$books` is as visible as the property.

### Two stored properties, two jobs

- `_books: Relationships<Book>` is the live storage. A view assigns it, and SwiftUI installs it because it is a stored
  `DynamicProperty`. In a model it stays empty.
- `_relationship_books: _RelationshipStorage<_Relationship_books>` is the marker that `@References` already uses. Its
  type carries the description, so the database learns the rule and the inverse from the type before any value exists,
  which it needs to build the schema and to cascade a delete that arrives from sync at launch. Decoding gives it the
  holder's id and zone from the decoder's `userInfo`, and no references.

Both are left out of the JSON by `KeyedEncodingContainer`/`KeyedDecodingContainer` overloads that write and read
nothing. The marker is read as optional first, so recording a schema sees its annotations. The schema records it as
`"_relationship_books": {"x-delete-rule": "cascade", "x-reference": "Shelf.books: References<Book>"}`, the same
declaration text `@References` writes, so pairing, cascade, `deleteOrphans`, validation and sync treat both kinds
alike. The property name comes from the `x-reference` text, not from the schema key.

The schema key is what tells the kinds apart where it matters: `JSONSchema.readsReferences` is true only for a type with
a `@Reference` or `@References` property, whose key is not `_relationship_…`. Only such a type is fetched with its
references, only its values hear of a reference added or removed, and only a query on it follows every reference. A
query on a type with only the new kinds follows references only when its predicate tests one.

### `$books` chooses by the holder's type

`Relationships.held(by:from:)` has two overloads, and the compiler picks one where the macro's code is compiled:

- `Holder: Encodable & Identifiable & Sendable` (a model) builds relationships from the marker's address, held by the
  model itself, with the description's `deleteRule` and `source`. Any ids the marker holds, as when its type also has
  an old kind and was decoded with references, are dropped, so the context always reads afresh.
- `Holder: View` returns `_books` as the view was handed it.

No type is both, and a type that were would be ambiguous at compile time rather than wrong at run time.

### Reading in a view

`Relationships` conforms to `DynamicProperty` (with SwiftUI only) and keeps:

- `@Environment(\.recordsContext)`, the context the `database` modifier puts in the environment,
- `@State` `LastRead<Book>`, the same cache `@Records` and `@Referenced` keep, which lives as long as the view.

Before each body, `update()` asks `LastRead` to bring the values up to date: the ones read last, with each changed
value read again, while the property's references are unchanged, or else everything afresh with one query for the
references and one batched query for their values. While the body runs, `wrappedValue`, `endIndex` and the subscript
read what `LastRead` holds and register keyed observation: the list's dependencies on every read, and a value's own
dependency when that value is read. A reference added or removed refreshes the list, and an edit to one book refreshes
only the views that read that book.

### Key paths and predicates

A `$books` key path cannot be found in the JSON, since `$books` is computed. Instead, `relationshipEnd()` reads it on
Versioning's placeholder value, whose `$books` names its own type and property, and keeps the answer per key path. The
id-only reads and writes combine that with the id to make a `Relationship.Reference.Path`, the address each end of a
reference row has, and reuse what `@References` uses: one indexed read of the holder's references, then its targets.

In a predicate, `\Book.$authors` is found by `relationshipEnd()` too, since the handle encodes nothing for Versioning
to find in the JSON. The type and name it gives are checked against the pairings, and from there the translator treats
the property exactly as a `@References` property: `isEmpty`, `count`, `contains(author)` and
`contains { $0.id == x }` read the references table alone. `$0.$shelf.id` reads the `@Relationship` itself the same way.

Any other test on the values, `$0.$tags.contains { … }`, reads their rows. The values meeting the test are
selected from their own rows first, `SELECT t0.id FROM "values" AS t0 WHERE t0.type = 'Tag' AND …`, then the holders
of references to them, from the far end's index, so every book is found at once rather than tested one by one.
`allSatisfy` is the books holding no tag that fails the test. A context writes the drafts of each type a type's
relationships hold into its query's savepoint, since the test reads them.

### Writing

`insert` and `remove` read the property's current values through the context, then hand the context a one-element
`CollectionDifference`, as `@Referenced` does. The context writes the reference row as a draft in the holder's zone,
replaces the old one on a side that holds one, and inserts a value it has none of.

### Bindings

The `ForEach` initializer observes which values there are (the list's membership stamp), lays out rows by id, and
builds each row a binding with the private `binding(to:)`. Its getter looks the id up in the values `update()` read and
observes only that value's stamp, so an edit refreshes its row alone. Its setter checks the id, then calls
`context.insert(_:zone:)` in the zone of the holder. The `List` initializer wraps the same `ForEach`.

### Equality, hashing and concurrency

`Relationships` compares and hashes its address alone, so a `Hashable` model stays `Hashable` and two lists from
different values differ. It is `Sendable`, and decoding and merging happen off the main actor. Its SwiftUI parts
are touched only on the main actor, inside `MainActor.assumeIsolated`.

## `@Relationship`: one value

```swift
struct Book: Codable, Identifiable {
    var id: String
    @Relationship(from: \Shelf.books) var shelf: Shelf?
    @Relationship(deleteRule: .deleteOrphans) var cover: Cover?
}

struct BookShelf: View {
    @Relationship var shelf: Shelf?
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
- `$shelf` is a `Related<Shelf>`, the singular `Relationships`. It is named `Related` because `Relationship` is the
  namespace of `Relationship.DeleteRule`. It carries `id: Shelf.ID?` (the shelf's id in a view, `nil` in a model,
  which holds no id), `deleteRule`, `inverse` and `isLive`.
- `$shelf.insert(_:)` points the book at another shelf, replacing the reference, and `$shelf.remove()` drops it, as does `$shelf.remove(shelf)`, but only while the book holds that shelf. Both
  use the environment's context, warn without one, and return whether they changed anything. `insert(_:using:)`,
  `remove(using:)` and `remove(_:using:)` take a context and work anywhere. The shelf let go of follows the rule, as for the plural.
- `$shelf.binding` is a `Binding<Shelf?>` for a `Picker` or a detail view. Setting a value with the same id drafts an
  edit of the shelf itself, another id points the book at it, and `nil` removes the reference. It never deletes.
- Reads without the holder: `context.fetch(book.$shelf)` and `context.fetch(\Book.$shelf, of: "b1")`, and the same on
  `Database`, each give `Shelf?`.
- Writes by key path: `context.insert(shelf, into: book, at: \.$shelf)`, `context.remove(_:from:at:)`, and the batch
  `insert`/`remove` forms by value and by id, as for the plural.
- Predicates: `#Predicate<Book> { $0.$shelf.id == shelfID }`, `$0.$shelf.id == nil` and `!=`.
- The macro writes what `@Relationships` writes, with `Related<Shelf>` as the storage and `isMany` `false`.

## Not yet

- **Predicates through a related value's relationships**, such as `$0.$tags.contains { $0.$books.isEmpty }`.
- **Predicates on a `@Relationship`'s value**, such as the shelf's name. `$0.$shelf.id` works.
- **Retiring the old kinds.** `Reference`, `References`, `@Reference`, `@References` and `@Referenced` stay until
  the new pair has replaced them in the app.
