# `@Relationships`

`@Relationships` declares a relationship to many values with one attribute that works in both places it is needed: on a
model struct, where it describes the relationship, and in a SwiftUI view, where it shows the related values live.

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

It sits beside `@Reference` and `@References`, which stay as they are. The two kinds pair with each other, so
`@Reference(from: \Shelf.books) var shelf: Reference<Shelf>` answers a `@Relationships` property.

## Public behavior

### The attribute

| Form | Meaning |
| --- | --- |
| `@Relationships var books: [Book]` | One-sided, or answered by a `from:` on `Book`. Deleting the holder deletes only the references. |
| `@Relationships(deleteRule: .cascade)` | Deleting the holder deletes the books too. Needs an answer on `Book` that holds one. |
| `@Relationships(deleteRule: .deleteOrphans)` | Deleting the holder deletes each book nothing else refers to. |
| `@Relationships(from: \Book.authors)` | This property is the other side of `Book.authors`. `\Author.self` makes a property its own other side. |

The property is a single `var` of type `[Target]` with no initial value. Any other shape, such as `References<Book>`
or `Book?`, is refused with a Fix-It that writes `[Book]`.

### In a model

- `books` is always empty. A model never holds the related values, so its JSON never holds them either: a `Shelf`
  encodes as `{"id":"s1"}`.
- `$books` is a `Relationships<Book>` that knows which property of which value it belongs to. It is empty and not
  live, but it carries the attribute's details: `$books.deleteRule` and `$books.inverse` (the `from:` name, or `nil`).
- A value fetched from the database has its references filled while decoding, so `$books` also knows the zone it came
  from. A value made in code names itself, and the context finds its zone as it does for `@References`.
- Writes go through a context: `try shelf.$books.insert(book, using: context)` and
  `try shelf.$books.remove(book, using: context)`. Each returns whether it changed anything. A book the context has
  none of is inserted with its reference, and so is the shelf.
- Reads go through a context too: `try context.fetch(shelf.$books)` gives `[Book]`, drafts included.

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
  which it needs to build the schema and to cascade a delete that arrives from sync at launch. Decoding fills it from
  the references the database passes in the decoder's `userInfo`.

Both are left out of the JSON by `KeyedEncodingContainer`/`KeyedDecodingContainer` overloads that write and read
nothing. The marker is read as optional first, so recording a schema sees its annotations. The schema records it as
`"_relationship_books": {"x-delete-rule": "cascade", "x-reference": "Shelf.books: References<Book>"}`, the same
declaration text `@References` writes, so pairing, cascade, `deleteOrphans`, validation and sync treat both kinds
alike. The property name comes from the `x-reference` text, not from the schema key.

### `$books` chooses by the holder's type

`Relationships.held(by:from:)` has two overloads, and the compiler picks one where the macro's code is compiled:

- `Holder: Encodable & Identifiable & Sendable` (a model) builds relationships from the marker's references, held by
  the model itself, with the description's `deleteRule` and `source`.
- `Holder: View` returns `_books` as the view was handed it.

No type is both, and a type that were would be ambiguous at compile time rather than wrong at run time.

### Reading in a view

`Relationships` conforms to `DynamicProperty` (with SwiftUI only) and keeps:

- `@Environment(\.recordsContext)`, the context the `database` modifier puts in the environment,
- `@State` `LastRead<Book>`, the same cache `@Records` and `@Referenced` keep, which lives as long as the view,
- `loaded`, the values read for the current body.

Before each body, `update()` asks `LastRead` for the values: the ones read last, with each changed value read again,
while the property's references are unchanged, or else everything afresh with one query for the references and one
batched query for their values. While the body runs, `wrappedValue`, `endIndex` and the subscript register keyed
observation: the list's dependencies on every read, and a value's own dependency when that value is read. A reference
added or removed refreshes the list, and an edit to one book refreshes only the views that read that book.

### Writing

`insert` and `remove` read the property's current values through the context, then hand the context a one-element
`CollectionDifference`, as `@Referenced` does. The context writes the reference row as a draft in the holder's zone,
replaces the old one on a side that holds one, and inserts a value it has none of.

### Equality, hashing and concurrency

`Relationships` compares and hashes its references alone, so a `Hashable` model stays `Hashable` and two empty lists
from different values differ. It is `Sendable`, and decoding and merging happen off the main actor. Its SwiftUI parts
are touched only on the main actor, inside `MainActor.assumeIsolated`.

## Not yet

- **Predicates.** `#Predicate { $0.books.contains(...) }` has no path into the JSON, because `books` is a computed
  property. Query through the other side, or through a `@References` property, until the plain-text reference fetch
  exists.
- **Batch and key-path writes.** `Batch.insert(_:into:at:)` and `Context.insert(_:into:at:)` take
  `@Reference`/`@References` key paths. A `@Relationships` property is written with `insert(_:using:)` on a context.
- **To-one.** A singular `@Relationship` is the next step. Until then, `@Reference` holds one.
