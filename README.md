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

struct Item: Codable, Sendable { var id: String; var name: String }

let database = try Database(for: Item.self)                // Application Support/database.sqlite
let other = try Database(for: [Item.self], url: someURL)   // your own file
let scratch = try Database(for: Item.self, url: nil)       // in memory
```

Each type's `JSONSchema` is kept in memory as `database.schemas`, keyed by the type's name.
A stored value the current type cannot decode is treated as missing.
Registered types must be `Sendable`, so their own merge can run from any thread.

### Saving from a server

```swift
database.mergeStrategy = .ours   // the default
try database.save(downloaded: responseBody, type: "Item", tag: eTag, partition: "zoneA")
```

The JSON's `"id"` identifies the value. When the stored value has unsynced local changes, the two merge:
a registered type, and each of its properties that conforms to `Mergeable`, settles conflicts by its own
rules, and anything left keeps the `mergeStrategy` side. Only SQLite errors throw. Invalid JSON, a missing
`"id"` or JSON the type cannot read is logged instead.

`Database` is a `Sendable` class whose calls are synchronous. A `Mutex` gives one caller at a time
exclusive use of the connection, so it can be shared across threads and tasks.

## Requirements

- Swift 6.3 or later (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS or visionOS 26, or Linux with `libsqlite3-dev`
