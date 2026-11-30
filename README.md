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

try database.save(note)
try database.save([note, other])
try database.remove(note)
try database.remove(Note.self, id: "42")
let note = try database.fetch(Note.self, id: "42")

try database.transaction { database in
    database.save(note)
    database.remove(old)
}
```

`Database<Server>` is generic over the server it syncs with, and `LocalDatabase` is `Database<Local>`, which never
syncs. Every value lives in one SQLite file, `file: nil` keeps it in memory, and `Database.defaultFile` is
`<Server>.sqlite` in a `Database` folder in Application Support.

Each value is stored under its server's `Identifier`, written as JSON with sorted keys and no `null` fields, such as
`{"id":"42","type":"Note"}`. The identifier's `type` and `zone` are indexed. Because a `nil` field reads the same as a
missing one, an identifier type may gain optional fields without losing what is stored.

Each registered type's `JSONSchema` is kept in memory. A stored value the current type cannot decode is fetched as
missing.

### Zones

Every identifier has a `zone`, a group of values a server keeps, shares and removes together. Its type, `Zone`, decides
how an app names one:

- `DefaultZone`, an enum whose only case is `.default`, means a server without zones. It is stored as absent.
- An optional zone, such as `String?`, has a default zone, `nil`. `Local` and `CouchSyncServer` use `RecordID<String?>`.
- Any other zone, such as `String`, must always be named.

Every call takes `in zone:`, and a database whose zone is `DefaultZone` or optional also has each call without it, for
the default zone:

```swift
try database.save(note, in: "work")
let work = try database.fetch(Note.self, id: "42", in: "work")
try database.save(note)                // the default zone
try database.remove(zone: "work")      // here only. A server's own method removes a zone there.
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
- An app edit keeps top-level keys its registered type does not declare, so an older app never removes a newer
  version's data.
- An app edit over a synced value its registered type cannot read is ignored, so an app never uploads its own shape
  over another version's. A removal still applies.

### Syncing

A server conforms to `SyncableServer`. The protocol holds only what the database calls while it syncs:

```swift
public protocol SyncableServer: Sendable {
    associatedtype Identifier: DatabaseIdentifier
    associatedtype Token: Codable & Sendable = Never
    associatedtype Entity: Sendable = Database<Self>.Row
    associatedtype Account: Hashable & Codable & Sendable = Never

    var account: Account? { get async throws }
    var allZones: Set<Identifier.Zone> { get async throws }
    func encode(_ row: Database<Self>.Row, schemas: [String: JSONSchema], reading: (Identifier) throws -> Data?) throws -> [Entity]
    func decode(_ entity: Entity, schemas: [String: JSONSchema]) throws -> [Database<Self>.Row]
    func fetch(since token: Token?, into page: Database<Self>.Page) async throws
    func send(_ entities: [Entity], batch: @Sendable ([Entity]) throws -> Void) async throws
}

let database = try Database(for: Note.self, server: NotesServer())
try await database.sync()
```

- `Token` is the server's bookmark, such as a `Date` or a cursor per zone. The database stores it in the same
  transaction as the page it covers, so a sync that stops partway resumes where it left off.
- `fetch` saves each page with `page.save(entities, removing: ids, through: token)`. A server that learns of a removed
  zone from its fetch calls `page.remove(zone:)`.
- `encode` turns a pending row into the server's entities. A row whose `json` is `nil` is a removal. `reading` gives
  read-only access to other stored values, such as to follow a relationship.
- `decode` turns an entity back into rows, with no access to the database, so entities decode the same in any order.
- `send` uploads entities and hands back each batch the server saved. A row is confirmed when an entity for it comes
  back, with the new tag. A row the server leaves out stays pending.
- A server that keeps JSON leaves `Entity` as `Database.Row`, whose `encode` and `decode` pass rows through.
- A server with accounts answers `account`. When it changes, `sync` removes everything before fetching. A server with
  `Account == Never` keeps the default, which is always `nil`.
- A server with zones lists them in `allZones`. `sync` asks before fetching and again after sending, and removes each
  zone the last list had but the new one lacks. A zone never listed is never removed, so the default, an empty list,
  removes nothing. A server whose zone is `DefaultZone` keeps the default `[.default]`.

A server whose `Token` is `Never`, the default, has nothing to fetch or send, so `sync()` on its database does nothing.
`Server.Zone` is shorthand for `Server.Identifier.Zone`, except in a `where` clause, which needs the full name,, and `DatabaseIdentifier<Zone>` names an identifier by its zone.
Overlapping calls to `sync()` share work: while one runs, every new call waits for the one run queued after it.

### CloudKit's public database

`SwiftDatabaseCloudKit` includes `PublicCKServer`, whose `Entity` is `CKRecord`:

```swift
import SwiftDatabaseCloudKit

let database = try Database(for: Note.self, server: PublicCKServer())
try await database.sync()
```

Each value is a record of its type's name, named `<type>:<id as JSON>`, with the value's JSON in a `json` field.
Removals are kept as records with `isDeleted` set to `1`, since the public database never reports deletions. In the
CloudKit Dashboard, mark `modificationDate` queryable and sortable for each record type.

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
sync. `allZones` lists its databases, so one that disappears from the server is removed on every device, and the token
holds each database's `last_seq`. CI runs two devices against a real CouchDB server on Linux.

`Database` is a `Sendable` class whose calls are synchronous except `sync()`. A `Mutex` gives one caller at a time
exclusive use of the connection, so it can be shared across threads and tasks.

## Requirements

- Swift 6.3 or later (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS or visionOS 26, or Linux with `libsqlite3-dev`
