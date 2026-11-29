# swift-database

An easy-to-use SQLite wrapper for storing Swift structs, built for Swift 6 strict concurrency.

## Installation

```swift
.package(url: "https://github.com/JonathanStorey/swift-database", branch: "main")
```

```swift
.product(name: "SwiftDatabase", package: "swift-database")
```

## Usage

```swift
import SwiftDatabase

struct Item: Codable { var id: String; var name: String }

let database = try Database(for: Item.self)                          // Application Support/<bundle id>/Database/
let other = try Database(for: [Item.self], store: .folder(someURL))  // your own folder
let scratch = try Database(for: Item.self, store: .inMemory)         // in memory
```

An app can open several databases at once, in memory and on disk side by side. Each partition is its own
SQLite file in that folder: `_default.sqlite` for the default partition and
`<name>.sqlite` for each named one. A partition name is 1 to 100 lowercase letters, digits, `-` or `_`, and
cannot start with `_`.

Each type's `JSONSchema` is kept in memory as `database.schemas`, keyed by the type's name.
A stored value the current type cannot decode is treated as missing.

### Saving

The app saves insertions and removals of its values:

```swift
try database.save([.insert(note), .remove(oldNote)])
```

A sync engine saves what the server sent, and hands back each pending change once the server accepts it:

```swift
try database.save(server: [.insert(type: "Note", key: "42", in: "zoneA", json: body, tag: eTag)])
for change in try database.pendingChanges() { /* send it, set its row's tag, then save(server:) it */ }
```

When a server value meets unsynced local changes, the two merge: a registered type, and each of its
properties that conforms to `Mergeable`, settles conflicts by its own rules, and anything left keeps the
`mergeStrategy` side. Only SQLite errors throw. Invalid JSON or JSON the type cannot read is logged instead.

`Database` is a `Sendable` class whose calls are synchronous. A `Mutex` gives one caller at a time
exclusive use of the connection, so it can be shared across threads and tasks.

## Requirements

- Swift 6.3 or later (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS or visionOS 26, or Linux with `libsqlite3-dev`
