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

struct Item: Codable { var id: String; var name: String }

let database = try Database(for: Item.self)   // Database.rootURL: Application Support/<bundle id>/Database/
```

Every change names a `Database.Storage`, which defaults to `.default`. Each store is its own SQLite file in
that folder: `_default.sqlite` for the default store, and the hex of the name's UTF-8 bytes for each named one,
such as `store: "Work"` in `576f726b.sqlite`. Names are kept exactly, so one can match a server zone's name, and
`database.url(for:)` gives any store's file. `.inMemory` keeps values in memory only, and a sync engine never
sees them. A store name is 1 to 124 UTF-8 bytes.

Each registered type's `JSONSchema` is kept in memory.
A stored value the current type cannot decode is treated as missing.

### Saving

The app saves insertions and removals of its values:

```swift
try database.save([.insert(note), .remove(oldNote)])
```

A sync engine saves what the server sent:

```swift
try database.save(server: [.insert(type: "Note", key: "42", store: "zone-a", json: body, tag: eTag)])
```

When a server value meets unsynced local changes, the two merge: a registered type, and each of its
properties that conforms to `Mergeable`, settles conflicts by its own rules, and anything left keeps the
`mergeStrategy` side.

Only SQLite errors throw. Everything else is handled silently and logged:

- A body that is not a JSON object is ignored. From a server, its tag is still kept, so the next upload
  does not conflict.
- A server value with no `"id"`, or another one, is saved under the server's key.
- A server value the registered type cannot read, with a declared key of another type or missing, such as an older or
  newer version's, is saved as sent and replaces unsynced local changes, so an app never uploads its own shape over
  another version's. Keys the type does not declare never stop a merge.
- Stored data that cannot be read gives way: the server's value wins, and an app edit is saved as new.
- An app edit keeps top-level keys its registered type does not declare, so an older app never removes a
  newer version's data.
- An app edit over a synced value its registered type cannot read is ignored, so an app never uploads its own shape
  over another version's. A removal still applies.

### Syncing

A server conforms to `SyncableServer`: it picks a `Token`, its bookmark for what it has already sent, fetches what
changed in one store since a token, handing over each page with the token that covers it, and sends local changes.

```swift
struct NotesServer: SyncableServer {
    func fetch(since token: Date?, in storage: Database.Storage, schemas: [String: JSONSchema],
               batch: @Sendable ([Database.Change], Date) throws -> Void) async throws { ... }

    func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema],
              batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws { ... }
}

let database = try Database(for: Note.self, server: NotesServer())
try await database.sync()                 // every store, in parallel
try await database.sync(in: "zone-a")     // one store
```

Each sync first calls `fetch` with `storage` set to `nil`, for every store at once, then once per store. A server
does its work in whichever call fits it: one with no stores, or one that fetches every store together, handles `nil`,
and one with a feed per store handles each named store. The app never handles tokens. Each store keeps its server's latest token inside its own file, and the token for every store lives in the default store's file, saved in the same
transaction as the page it covers, so a sync that stops partway resumes where it left off, even after relaunch. A
token that no longer decodes, such as one from another server type, is logged and fetches everything again.
`removeAll` forgets it too.

A server with accounts, such as a private CloudKit database, answers `account()` with the signed-in account. When it
differs from the account last synced, such as after switching accounts or signing out, `sync` removes every store
before fetching, since those values belong to the other account. Values saved before the first account are kept and
sent to it. A server without accounts leaves `account()` out, and its default always answers `nil`.

A server with stores of its own, such as zones, answers `stores()` with every one it has. A store that synced before
but is missing from the list was removed on the server, so `sync` removes it too, along with any changes not sent
yet. A store the app has never seen is fetched by `sync()`, and one that never synced is kept and sent, so the server
creates it. The default store is never removed. A server without stores leaves `stores()` out, and its default always
answers `nil`.

After fetching, `sync` hands the server every change it has not confirmed. The server batches, orders and retries
them however it needs, and reports each accepted batch with each change's new tag. A confirmed value becomes the
last synced one, and an edit made while the upload was in flight stays pending against it, so it is sent next and
never merged twice. A change the server leaves out stays pending for the next sync.

### CloudKit's public database

`SwiftDatabaseCloudKit` includes `PublicCKServer`, which syncs the default store with a container's public database:

```swift
import SwiftDatabaseCloudKit

let database = try Database(for: Note.self, server: PublicCKServer())
try await database.sync()
```

Each value is a record of its type's name, named `<type>:<key>`, with the value's JSON in a `json` field. Removals
are kept as records with `isDeleted` set to `1`, since the public database never reports deletions. In the CloudKit
Dashboard, mark `modificationDate` queryable and sortable for each record type. To sync when another device saves,
subscribe with a `CKQuerySubscription` and call `sync()` when its notification arrives.

### CouchDB

`SwiftDatabaseCouchDB` includes `CouchSyncServer`, which syncs every store with a CouchDB server, on Apple platforms
and Linux:

```swift
import SwiftDatabaseCouchDB

let server = CouchSyncServer(url: URL(string: "http://localhost:5984")!, username: "admin", password: "secret")
let database = try Database(for: Note.self, server: server)
try await database.sync()
```

Each store is its own CouchDB database: `swiftdb_default` for the default store, and `swiftdb-` followed by the name in
lowercase base32 for each named one. Each value is a document named `<type>:<key>`, with the value's JSON in a `json`
field and its `_rev` as the tag, so an upload made against an older revision is refused and merged on the next sync.
The token is the database's `last_seq`. Deleting a store's CouchDB database removes that store on every device.
CI runs two devices against a real CouchDB server on Linux.

`Database` is a `Sendable` class whose calls are synchronous. A `Mutex` gives one caller at a time
exclusive use of the connection, so it can be shared across threads and tasks.

## Requirements

- Swift 6.3 or later (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS or visionOS 26, or Linux with `libsqlite3-dev`
