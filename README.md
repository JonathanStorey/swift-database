# swift-database

An easy-to-use SQLite wrapper for storing Swift structs, built for Swift 6 strict concurrency.

## Installation

```swift
.package(url: "https://github.com/JonathanStorey/swift-database", branch: "main")
```

```swift
.product(name: "SwiftDatabase", package: "swift-database"),
.product(name: "SwiftDatabaseCloudKit", package: "swift-database"),   // optional, for CloudKit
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
missing.

### Zones

Every value has a `zone`, a group of values a server keeps, shares and removes together. The server's `Zone` type
decides how an app names one, and anything else the server needs in an address, such as a CloudKit zone's owner, goes
inside it:

- `DefaultZone`, an enum whose only case is `.default`, means a server without zones. It is stored as absent.
- An optional zone, such as `String?`, has a default zone, `nil`. `Local` and `CouchSyncServer` use `String?`.
- Any other zone, such as `String`, must always be named.

Every call takes `in zone:`, and a database whose zone is `DefaultZone` or optional also has each call without it, for
the default zone:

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
conforms to `Mergeable`, settles conflicts by its own rules, and anything left keeps the `mergeStrategy` side.

Only SQLite errors throw. Everything else is handled and logged:

- A body that is not a JSON object is ignored. From a server, its tag is still kept, so the next upload does not
  conflict.
- A server value the registered type cannot read, with a declared key of another type or missing, such as an older or
  newer version's, is saved as sent and replaces unsynced local changes, so an app never uploads its own shape over
  another version's. Keys the type does not declare never stop a merge.
- Stored data that cannot be read gives way: the server's value wins, and an app edit is saved as new.
- An app insert keeps top-level keys its registered type does not declare, so an older app never removes a newer
  version's data.
- An app insert over a synced value its registered type cannot read is ignored, so an app never uploads its own shape
  over another version's. A deletion still applies.

### Syncing

A server conforms to `SyncableServer` and owns how it syncs. `sync()` calls `fetchChanges(into:)`, then
`sendChanges(from:)`, so every upload carries the server's latest tag, and each works through a `Session`:

```swift
public protocol SyncableServer: Sendable {
    associatedtype Zone: Hashable & Codable & Sendable = DefaultZone
    associatedtype Token: Codable & Sendable = Never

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
current JSON), `revert` (the difference back to the base, the last synced JSON) and `tag` (the server's version of
that base).

| Operation | `value` | `revert` | `tag` | Used for |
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
`json` is `nil` is a removal. A row the database hands a server carries its `revert`, read-only, whose paths name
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

A server converts between rows and its own format, such as `CKRecord`, itself.

A server that syncs on its own schedule, such as one built on `CKSyncEngine`, implements `start(session:)`. The
database calls it once, from `database.start()` or the first `sync()`, and again after it throws. The server may keep
its session to save what arrives between syncs, and call `session.observe` to hear the app's own changes, whose
`author` is `nil`. A session does not keep its database alive: once the database is released, it throws
`DatabaseError.closed`.

A server whose `Token` is `Never`, the default, has nothing to fetch or send, so `sync()` on its database does nothing.
Overlapping calls to `sync()` share work: while one runs, every new call waits for the one run queued after it.

### CloudKit's public database

`SwiftDatabaseCloudKit` includes `PublicCKServer`, which syncs a container's public database by querying each record
type:

```swift
import SwiftDatabaseCloudKit

let database = try Database(for: Note.self, server: PublicCKServer())
try await database.sync()
```

Each value is a record of its type's name, named `<type>:<id as JSON>`, with the value's JSON in a `json` field.
Removals are kept as records with `isDeleted` set to `1`, since the public database never reports deletions. In the
CloudKit Dashboard, mark `modificationDate` queryable and sortable for each record type.

### Records with real fields

`CKRecordEncoder` encodes a row as a record whose fields are the value's own top-level keys, typed from its schema:
`Int64`, `Double`, `String`, `Bytes` and lists of them. A `Date` is a `Double` with `.deferredToDate`, the default,
or a Date/Time field with `.timestamp`. A `Decimal` is a `String` of its exact text with `.string`, the default, or a
`Double` with `.double`. Anything else, such as a nested object,
goes in one `json` field. A row with a tag sets only the keys its `revert` names, so only what changed is sent:

```swift
let encoder = CKRecordEncoder(schemas: database.schemas)
let record = encoder.encode(row: row)        // row.revert names what changed since the last sync

let decoder = CKRecordDecoder(schemas: database.schemas)
batch.merge(row: decoder.decode(record, in: zone)!)   // or decode(record) for a server without zones
```

`CKRecordDecoder` reads each field back in its natural form, a Date/Time as seconds since 2001, and adds the `json`
field's entries for keys without a field. The schema turns an `Int64` `0` or `1` back into a `Bool` and a `String`
back into a `Decimal`'s exact number. Nothing is checked, so another version's fields are read as they are.

### iCloud with CKSyncEngine

`SwiftDatabaseCloudKit` also includes `CKRecordServer`, which syncs the signed-in user's private and shared databases
through two `CKSyncEngine`s, with zones, pushes and sharing:

```swift
import SwiftDatabaseCloudKit

let server = CKRecordServer()
let database = try Database(for: Note.self, server: server)
try await database.start()                 // the engines sync on their own from here
try database.transaction { $0.insert(note) }   // the user's own default zone, `SwiftDatabase`
try database.transaction { $0.insert(note, in: CKRecordServer.ZoneID(name: "Work")) }
let share = try await server.share(zone: CKRecordServer.ZoneID(name: "Work"))   // for UICloudSharingController
try await server.accept(metadata)          // a share another user sent: its zone arrives with them as `owner`
server.status.isSending                    // observable progress, pending count, errors and refusals
```

Each value is a record named `<type>:<id as JSON>` in its zone, whose fields `CKRecordEncoder` writes, so a change
sends only the keys that changed. Fields are not end-to-end encrypted, and a record over 1 MB is refused. The database's pending values are the list of what to send, so the engines are handed
them again at each start, and at most a thousand at a time. A conflict merges with the server's record and sends
again. Signing out or switching accounts removes everything, a zone removed on the server is removed here, and after
an encrypted-data reset every value is sent again. The app needs the iCloud capability with CloudKit, the Remote
notifications background mode, and `CKSharingSupported` in its Info.plist. CI only compiles it and tests its record
mapping, since it needs a signed-in device.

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
