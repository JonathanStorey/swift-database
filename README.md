# swift-database

An easy-to-use SQLite wrapper for storing Swift structs, built for Swift 6 strict concurrency.

## Installation

```swift
.package(url: "https://github.com/JonathanStorey/swift-database", branch: "main")
```

```swift
.product(name: "SwiftDatabase", package: "swift-database"),
.product(name: "SwiftDatabaseCouchDB", package: "swift-database"),    // optional, for CouchDB
```

## Usage

```swift
import SwiftDatabase

struct Note: Codable, Identifiable { var id: String; var title: String }

let database = try LocalDatabase(for: Note.self)   // Application Support/<bundle id>/Database/Local.sqlite

try database.transaction { batch in   // the only way the app writes, saved as one SQLite transaction
    batch.insert(note)                  // inserts, or replaces the stored value with the same id
    batch.insert([note, other])
    batch.delete(old)
    batch.delete(Note.self, id: "42")
}
let note = try database.fetch(Note.self, id: "42")

let observer = database.observe { transaction in   // until `observer` is released
    print(transaction.ids, transaction.author ?? "the app")
}
```

`observe` hands every observer each committed transaction, in commit order: the identifiers it saved or removed, and
its `author`, `nil` for the app or the server's type name. A handler runs after the write returns, on the database's
own serial queue, so it may read and write the database, a writer never waits for it, and it hops to the main actor
itself to update the UI.

`Database<Server>` is generic over the server it syncs with, and `LocalDatabase` is `Database<Local>`, which never
syncs. Every value lives in one SQLite file, `file: nil` keeps it in memory, and `Database.defaultFile` is
`<Server>.sqlite` in a `Database` folder in Application Support.

Each value is stored under its `Row.ID`, its type's name, its `Identifiable.id` and its zone, written as JSON with sorted
keys and no `null` fields, such as `{"id":"42","type":"Note"}`. Its `type` and `zone` are indexed. Because a `nil` zone
reads the same as a missing one, a server may move from `DefaultZone` to an optional zone without losing what is
stored.

Each registered type's `JSONSchema` is kept in memory. A stored value the current type cannot decode is fetched as
missing. A type's name is its bare name, without its module or enclosing types, so two registered types with one name,
such as `Library.Item` and `Store.Item`, throw as the database opens.

### Older values

A value saved by an older version lacks the keys of properties added since. `fetch` fills each one with an empty
value of the kinds the init's `defaults` names, `[.booleans, .numbers, .strings, .collections]` unless given:
`false`, `0`, `""`, `[]` or `[:]`. A type that conforms to `JSONDefaultable` supplies its own default, even when
`defaults` is empty, which suits an enum or a struct:

```swift
enum Priority: String, Codable, JSONDefaultable {
    case low, high
    static var defaultValue: Priority { .low }
}

let database = try Database(for: types, server: server, file: file, defaults: [.booleans, .numbers, .strings, .collections, .dates])   // also Date.distantPast
```

A value with a missing key that nothing fills is fetched as missing. Only a missing key is filled: a key holding
another type, a required `null` and an unknown enum case still fail, since a newer version wrote them.

### Zones

Every value has a `zone`, a group of values a server keeps, shares and removes together. The server's `Zone` type
decides how an app names one, and anything else the server needs in an address, such as a CloudKit zone's owner, goes
inside it:

- `DefaultZone`, an enum whose only case is `.default`, means a server without zones. It is stored as absent, and `nil`
  spells it, as it does an optional zone's default.
- An optional zone, such as `String?`, has a default zone, `nil`. `Local` and `CouchSyncServer` use `String?`.
- Any other zone, such as `String`, must always be named.

Every call takes `in zone:`, and a database whose zone is `ExpressibleByNilLiteral`, as `DefaultZone` and every
optional are, also has each call without it, for the default zone:

```swift
try database.transaction { $0.insert(note, in: "work") }
let work = try database.fetch(Note.self, id: "42", in: "work")
try database.transaction { $0.insert(note) }   // the default zone
try database.transaction { $0.delete(zone: "work") }   // every value in it, as deletions that sync
```

A default zone, `.default` or `nil`, is stored as absent, so a server that moves from `DefaultZone` to `String?` keeps
everything it stored.

### Merging

When a server value meets unsynced local changes, the two merge: a registered type, and each of its properties that
conforms to `Mergeable`, settles conflicts by its own rules, and anything left keeps the server's `mergeStrategy` side,
`.ours` unless the server says otherwise. A `LocalDatabase` never merges, since nothing arrives from a server.

Only SQLite errors throw. Everything else is handled and logged:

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

### Syncing

A server conforms to `SyncableServer` and owns how it syncs. `sync()` calls `fetchChanges(into:)`, then
`sendChanges(from:)`, so every upload carries the server's latest tag, and each works through a `Session`:

```swift
public protocol SyncableServer: Sendable {
    associatedtype Zone: Hashable & Codable & Sendable = DefaultZone
    associatedtype Token: Codable & Sendable = Never
    associatedtype Schema: Sendable = JSONSchema

    var mergeStrategy: KeepMerge<JSONRepresentation> { get }           // default: .ours
    func schema(for type: any Codable.Type) throws -> Schema           // default: the type's JSONSchema
    func start(session: Database<Self>.Session) async throws          // default: does nothing
    func fetchChanges(into session: Database<Self>.Session) async throws
    func sendChanges(from session: Database<Self>.Session) async throws
}

let database = try Database(for: Note.self, server: NotesServer())
try await database.sync()
```

A `Session` is what a server sees of the database. The app never gets one. It reads with `token(for:)`, `tokens()`,
`pending()`, `fetch(pending:)` and `fetch(id:)`, and writes only through `transaction { batch in }`, which applies
every operation in one SQLite transaction. Each operation is named for the columns of a stored row: `value` (the
current JSON), `patch` (the difference back to the base, the last synced JSON) and `tag` (the server's version of
that base).

| Operation | `value` | `patch` | `tag` | Used for |
|---|---|---|---|---|
| `merge(row:)` | merged | recomputed | row's | A row the server sent. Local edits merge on top. |
| `rebase(row:)` | kept | recomputed | row's | A row the server accepted, as it was sent. |
| `revert(id:)` | the base | `NULL` | kept | A change the server refused for good. |
| `delete(id:)` | deleted | | | A row the server removed. |
| `rebase(zone:)` | kept | from nothing | `NULL` | A zone the server lost, sent again as new. |
| `delete(zone:)` | deleted | | | A zone the server removed. |
| `rebaseAll()` | kept | from nothing | `NULL` | Everything the server lost, sent again as new. |
| `deleteAll()` | deleted | | | Every row and token, such as after signing out. |
| `save(error:for:)` | | | | The server's own bytes about a refusal, in the row's `error` column. |
| `save(token:for:)` | | | | A token under a key, or none with `nil`. |

A page and its token go in one transaction, so a sync that stops partway resumes where it left off. A row whose
`json` is `nil` is a removal. A row the database hands a server carries its `patch`, read-only, whose paths name
what changed since the last sync. `rebase(row:)` onto a row with neither JSON nor tag sends the value again as new. A
transaction returns the rows it could not rebase, which stay pending. A server with one token leaves out the key.
Any write but `save(error:for:)` clears a row's `error`, so a server can skip a refused row, which it reads in
`Row.error`, until the app saves it again.

```swift
try session.transaction { batch in
    for row in page { batch.merge(row: row) }
    batch.save(token: cursor)
}
```

A server converts between rows and its own format, such as `CKRecord`, itself. As the database opens, it asks the
server's `schema(for:)` to describe each registered type, and hands what it returns to the server as
`session.schemas`, keyed by type name. By default that is the type's `JSONSchema`. A server can return its own
description instead, worked out once, such as which fields a record holds, and can throw to refuse a type it can never
sync, which fails `Database.init` rather than the type's first send.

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

### CouchDB

`SwiftDatabaseCouchDB` includes `CouchSyncServer`, which syncs every zone with a CouchDB server, on Apple platforms
and Linux:

```swift
import SwiftDatabaseCouchDB

let server = CouchSyncServer(url: URL(string: "http://localhost:5984")!, username: "admin", password: "secret")
let database = try Database(for: Note.self, server: server)
try await database.sync()
try await server.remove(zone: "work")   // on the server, and on every device at its next sync
```

Each zone is its own CouchDB database: `swiftdb_default` for the default zone, and `swiftdb-` followed by the name in
lowercase base32 for each named one. Each value is a document named `<type>:<id as JSON>`, with the value's JSON in a
`json` field and its `_rev` as the tag, so an upload made against an older revision is refused and merged on the next
sync. Each database's `last_seq` is a token saved under its name, so a token whose database is no longer listed is a
zone removed on the server, and it is removed on every device. CI runs two devices against a real CouchDB server on Linux.

`Database` is a `Sendable` class whose calls are synchronous except `sync()`. A `Mutex` gives one caller at a time
exclusive use of the connection, so it can be shared across threads and tasks.

## Requirements

- Swift 6.3 or later (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS or visionOS 26, or Linux with `libsqlite3-dev`
