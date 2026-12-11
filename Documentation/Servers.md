# Building a server

Sync a database with any service by conforming a type to `SyncableServer`.

## Overview

A `SyncableServer` is everything a `Database` knows about the place it syncs with. The database owns the SQLite file,
merging, drafts and queries. The server owns the network: what to fetch, what to send, in what order, and how to retry.
The two meet only through a `Database.Session`, which the app never sees.

A server implements two or three methods, owns every policy, and writes only through one atomic transaction whose
operations are named for what they change. The hard parts are not the API but a handful of meanings, which
[Pay special attention](#pay-special-attention) gathers in one place before the detail.

## What the app writes, and what a server sees

An app works with its own models, such as a `Note` and a `Tag`. It relates them with `@Reference` and `@References`
properties, and adds and removes references through a context:

```swift
struct Note: Codable, Identifiable {
    var id: String
    var title: String
    @References var tags: References<Tag>
}

try context.insert(tag, into: note, at: \.tags)
```

A server never sees those models. It sees **snapshots**, each one stored value as JSON with its address, in two
kinds:

- **A value snapshot** for each model, of the model's type, such as `"Note"`. Its JSON holds the model's stored
  properties, `{"id": "n1", "title": "Groceries"}`, and never its references: `tags` is not in it.
- **A reference snapshot** for each reference, of type `"Reference"`, which the database defines and the app never
  declares or sees. Its JSON names the value holding the reference and the value it refers to,
  `{"source": {"type": "Note", "path": "tags", "id": "\"n1\""}, "target": {"type": "Tag", …}, …}`. A note with three
  tags is one value snapshot and three reference snapshots.

So every relationship a server syncs lives only in reference snapshots. Whatever form the server gives them on its
service, it must hand them back as reference snapshots, or the app loses them.
[References and relationships](#references-and-relationships) describes them in full.

## The round trip

Everything a server does comes down to one promise: **every snapshot it sends comes back from a later fetch as the same
snapshot.** The same `Snapshot.ID`, and JSON equal to what was sent, for value snapshots and reference snapshots
alike.

```text
app models ─▶ snapshots ─▶ sendChanges ─▶ the service's own form ─▶ fetchChanges ─▶ the same snapshots ─▶ app models
```

The service's own form is the server's `Entity`: a `CKRecord` with fields, a SQL row, a document, a reference folded
into a field of its holder's record. A lossy step, such as a date rounded to milliseconds, a key the service drops, or
a relationship kept as a record field and never turned back into reference snapshots, is data the app loses on every
device but the one that wrote it.

`encode(_:using:)` and `decode(_:using:)` are the whole conversion, and both `sendChanges` and `fetchChanges` go
through them. That makes the promise checkable without the service, as
[Validating the round trip](#validating-the-round-trip) describes.

## The life of a server

1. **`Database.init(for:server:file:)`** calls `schema(for:)` once for each registered type. A throw fails the open.
2. **It takes over the file** if another server synced it, as [Moving a file between servers](#moving-a-file-between-servers)
   describes. This happens before the server sees anything.
3. **`start(session:)`** runs once, as the `.database(for:server:)` modifier opens the database, from the app's own
   `database.start()`, or from the first `sync()`, and again only after it throws.
4. **`sync()`** calls `fetchChanges(into:)`, deletes every reference whose value is missing, then calls
   `sendChanges(from:)`. Overlapping calls share runs, so ten calls at once sync at most twice.

The database calls `sync()` as its `autosync` strategy says: after the app's saves pause, as the app leaves with changes
waiting and as it becomes active, as [Start syncing](Setup.md#start-syncing) describes. The app may call it too. A
server that schedules its own work, such as one built on `CKSyncEngine`, syncs from `start(session:)` on, and the app
opens it with `autosync: nil`.

`Local` is the smallest server there is. It names its zones and nothing else, so it never syncs, refuses nothing and
keeps no tags:

```swift
public struct Local: SyncableServer {
    public init() {}
}
```

## The protocol at a glance

| Requirement | Default | Decide it when |
|---|---|---|
| `associatedtype Token` | `Never` | The server syncs at all. `Never` means it never does. |
| `associatedtype Failure` | `Never` | The server refuses a value until the app changes it. `Error & Codable & Hashable`, as `Result` names its error `Failure`, so the server can throw the same type. |
| `associatedtype Tag` | `Never` | The server keeps a version of each value, such as an eTag, CloudKit system fields or when it last synced. `Codable & Hashable & Sendable`, and the app reads it with `context.tag(of:)`. |
| `associatedtype Schema` | `JSONSchema` | The server works out a record layout once per type. |
| `associatedtype Entity` | `Snapshot` | The server keeps values in its own form, such as a `CKRecord`. |
| `func schema(for:) throws -> Schema` | the type's `JSONSchema` | The server must refuse a type it can never sync. |
| `func encode(_:using:) throws -> [Entity]` | the snapshots | `Entity` is not `Snapshot`. |
| `func decode(_:using:) throws -> [Snapshot]` | the entities | `Entity` is not `Snapshot`. |
| `func validate(roundTripsIn:) throws` | samples of every type | The server checks its conversion another way. |
| `func start(session:) async throws` | does nothing | The server syncs on its own schedule, such as `CKSyncEngine`. |
| `func fetchChanges(into:) async throws` | does nothing when `Token == Never` | Always, for a server that syncs. |
| `func sendChanges(from:) async throws` | does nothing when `Token == Never` | Always, for a server that syncs. |

Anything else a server offers, such as removing a zone on the server or sharing one, is a method on the server's own
type, not on the protocol.

## Pay special attention

Most of a server is ordinary network code. These are the places where a reasonable guess loses data, each described in
full further on:

- **Rebase with the snapshot as it was sent.** When the service accepts an upload, `rebase(snapshot:)` takes the
  snapshot the server sent, never the current value, so an edit made during the upload stays pending.
  [Sending](#sending)
- **Save each page's token in the page's transaction.** A fetch that stops partway then resumes after the last page
  saved, never skipping one. [Tokens](#tokens)
- **Never change how a zone encodes.** The zone is part of every stored address, so a new encoding orphans every value
  stored under the old one. Encode the user's own zones as a bare string, so a file moving from `Local` keeps them.
  [Zones](#zones)
- **Hand references back as reference snapshots.** The database rebuilds relationships only from snapshots of type
  `"Reference"`. A reference the server keeps only as a field of its holder is invisible to the app.
  [References and relationships](#references-and-relationships)
- **Sync what you cannot read.** A snapshot whose type `session.schemas` does not know is a newer app version's. Sync
  it as plain JSON, never drop it. [Snapshots](#snapshots)
- **Return from `fetchChanges(into:)` only once everything fetched is saved.** The database then deletes every
  reference whose value is missing, so a reference saved before its value would be deleted.
  [What the database takes care of](#what-the-database-takes-care-of)
- **Enforce no delete rule the app lacks.** Delete rules run in the app and reach the server as ordinary removals. A
  service-side cascade deletes what the app never deleted. [What the database takes care of](#what-the-database-takes-care-of)
- **Never call `sync()` or `refresh()` from inside the server.** Both wait for the server's own work, so the call never
  returns. [Servers that sync on their own](#servers-that-sync-on-their-own)
- **Keep the server type's name.** Tokens are saved under it, so renaming the type looks like a switch of servers and
  every value is sent again. [Tokens](#tokens)
- **Make `encode(_:using:)` keep only what the service keeps**, such as dates rounded to the millisecond, so
  `database.validate()` reports a loss before a real value meets it. [Validating the round trip](#validating-the-round-trip)
- **Values stored under a key need nothing special.** They are snapshots of type `"DataStorage_<Name>"`, which
  `session.schemas` already lists. [Snapshots](#snapshots)

## Snapshots

A server reads and writes `Database.Snapshot`s. A snapshot is one stored value of any registered type, as SwiftData's
`DefaultSnapshot` carries a model of any type to and from a custom `DataStore`:

- **`id: Snapshot.ID`** is the value's address: its type's name (`"Note"`), its `Identifiable.id` as JSON, and its `zone`.
  The database stores it as canonical JSON, with sorted keys and `null` fields left out.
- **`json: Data?`** is the value, a JSON object. `nil` means a removal.
- **`tag: Tag?`** is the server's version of the last synced value, of its own `Tag` type, such as an eTag, `CKRecord`
  system fields or when the value last synced. The database stores it as JSON and never reads it, and the app reads it
  with `context.tag(of:)`. One that no longer decodes, such as after the server changed its `Tag` type, reads as `nil`,
  so the next upload goes as if the value never synced.
- **`modified: Date?`** is when the value was last saved, on the device that saved it. The database sets it on every
  app save. A server that stores it beside the value, such as in a CloudKit record field, and hands it back on fetch
  lets the later edit win a conflict. One that cannot store it may hand back its own modification time, so the later
  sync wins, or `nil`, so the local change wins.
- **`patch: JSONDifference?`** is read-only. On a pending snapshot, its paths name every key that changed since the last
  sync, so a server can upload changed fields only. A value that never synced patches back to nothing, so its patch
  names every key.
- **`failure: Failure?`** is why the server last refused the value, saved with `save(failure:for:)` and stored as JSON.
  The app reads it with `context.failure(of:)`. One that no longer decodes, such as after the server changed its
  `Failure` type, reads as `nil`.

The server builds the `Snapshot.ID` of everything it fetches with `Snapshot.ID(type:id:zone:)`. The type name must be the one the
app registered, which is a key of `session.schemas`.

**Values stored under a key have the same shape too**, as `@DataStorage` writes them: type `"DataStorage_Preferences"`
for a registered `Preferences`, the key as the id, and the value's JSON. `session.schemas` holds each registered type
under both names, with one schema the server described once, so a server needs nothing more for them. The name is
letters, digits and an underscore, which CloudKit takes as a record type. A stored value holds only one-sided
references, which `session.relationships` lists under the stored name too, such as `"DataStorage_Preferences.pinned"`.

**Reference snapshots have the same shape**: type `"Reference"`, the reference's id, and JSON naming both of its
values, as [What the app writes](#what-the-app-writes-and-what-a-server-sees) introduces.

**Not every snapshot has a schema.** A newer app version's types reach an older one as snapshots whose type
`session.schemas` does not know. A server must sync one it has no schema for as plain JSON, never drop it.

**A server that reshapes snapshots must give them back exactly**, as [The round trip](#the-round-trip) promises. A
server may store values however its service wants, such as a note's references folded into a `tags` field on the
note's record. Whatever it stores must let it rebuild each snapshot it was sent, with the same `id` and JSON: a server
folding references keeps each one's id and JSON in that field. Then it never needs the database's rules, such as how
a reference's id is made.

**Joins read the database.** `session.fetch(_:where:in:)` returns the snapshots of one type in one zone that a
`JSONFilter` accepts, as `CKQuery(recordType:predicate:)` finds records, such as every reference to or from a note:

```swift
let note: String = noteID.text   // the note's id, as a reference stores it
let references: [Database<NotesServer>.Snapshot] = try session.fetch("Reference", where: .or(
    .comparison(["source", "id"], .equal, .string(note)),
    .comparison(["target", "id"], .equal, .string(note))), in: zone)
```

## The session

A `Database<Server>.Session` is the server's only handle on the database. The app never gets one. It is a `Sendable`
struct that does not keep the database alive: once the database is released, each call throws `DatabaseError.closed`.
Each method uses the database's own name for the same thing.

### What a stored value holds

Each stored value is one row, keyed by its zone, type and id, with four columns that matter to a server:

- **`value`** is the current JSON, the app's latest. It is empty for a removal waiting to be sent.
- **`base`** is the last JSON the service confirmed, kept only while `value` differs from it. A value with a base is
  **pending**, and one that never synced has `null` as its base. A snapshot's `patch` is the difference from
  `value` back to the base, worked out as it is read.
- **`tag`** is the service's version of that base, such as an eTag or `CKRecord` system fields.
- **`modified`** is when `value` was last saved: by the app on this device, or as the service handed it back. A merge
  that keeps the local change keeps the later of the two dates.

```text
base (last synced) ──patch──▶ value (current)          tag: the service's version of the base
```

The app only changes `value`. A server only moves the base, and the verbs are git's: **merge** brings the service's
version in as the new base and merges the local changes on top, **rebase** moves the base without touching `value`,
so whatever differs stays pending on top, and **revert** throws the local changes away.

### Reading

| Member | Returns | Use it to |
|---|---|---|
| `schemas` | `[String: Schema]` | Look up a type's schema, keyed by name, including `"Reference"`'s. |
| `token(for:)` | `Token?` | Read where the last fetch under a key stopped. `nil` means fetch everything. |
| `tokens()` | `[String: Token]` | See every key with a token, such as to find a zone the service no longer lists. |
| `pending()` | `[Snapshot]` | Get everything to send, each with its `patch` and `tag`. A removal has no JSON. |
| `fetch(pending:)` | `[Snapshot]` | Get the pending snapshots of the ids an engine asks for. |
| `fetch(id:)` | `Snapshot?` | Read one stored snapshot, such as a holder to send along with its references. |
| `fetch(_:where:in:)` | `[Snapshot]` | Find the snapshots of one type in one zone that a `JSONFilter` accepts. |
| `observe(_:)` | `Observer` | Hear each committed transaction, such as the app's own changes. |

### Writing

Every write goes through `transaction { batch in … }`, which applies the batch's operations in order, in one SQLite
transaction, or none of them when the body throws. The body is synchronous, so do the network work before it. It
returns each snapshot `rebase(snapshot:)` could not apply, such as one whose JSON is not an object.

| Operation | `value` | `base` | `tag` | When the service |
|---|---|---|---|---|
| `merge(snapshot:)` | merged | the snapshot's, while it differs | the snapshot's | sent a value |
| `rebase(snapshot:)` | kept | the snapshot's, while it differs | the snapshot's | accepted a value or a removal as it was sent |
| `rebase(id:)` | kept | nothing | none | lost a value |
| `revert(id:)` | the base | none | kept | refused a change for good |
| `delete(id:)` | deleted | | | removed a value |
| `rebase(zone:)` | kept | nothing | none | lost a zone |
| `delete(zone:)` | deleted | | | removed a zone |
| `rebaseAll()` | kept | nothing | none | lost everything, such as after the user reset their data |
| `deleteAll()` | deleted, with every token | | | is no longer this user's, such as after signing out |
| `save(failure:for:)` | | | | refused a change the app's next edit may fix, kept until the row's next write |
| `save(token:for:)` | | | | finished a page, kept under a key |

`merge(snapshot:)` with a snapshot that has no JSON is `delete(id:)`, for a server whose pages list removals among the
changes. A rebase onto nothing drops a pending removal, since there is nothing left to remove.

### What to call when

- **A page of changes arrived:** `merge(snapshot:)` each value and reference, `delete(id:)` each removal, then
  `save(token:for:)`, all in one transaction.
- **An upload was accepted:** `rebase(snapshot:)` with the snapshot as it was sent and the service's new tag, never
  with the current value. A removal that was accepted is rebased as it was sent too, which deletes the row.
- **An upload conflicted:** nothing. It stays pending, the next fetch merges the service's version, and the next sync
  sends it again.
- **An upload was refused for good:** `revert(id:)`. **Refused until the app changes it,** such as a record too large:
  `save(failure:for:)`, and skip it while `failure` is set. The app shows why with `context.failure(of:)`.
- **The service lost a value, a zone or everything:** `rebase(id:)`, `rebase(zone:)` or `rebaseAll()`, so the app's
  values are sent again as new.
- **The service removed a zone:** `delete(zone:)`. **The user signed out or switched accounts:** `deleteAll()`.

## Zones

`Zone` is the library's own type, the same for every server, so a value keeps its zone when the app moves from one
server to another. It is a `name` and an `owner`:

- **`name`** follows CloudKit's rules for a zone name, the strictest of the services: 1 to 255 ASCII characters, not
  starting with `_`. Names compare exactly, so `"Work"` and `"work"` are two zones. An invalid name traps with a
  message, and `Zone.isValid(_:)` checks one first.
- **`owner`** is `nil` for a zone in the user's own account, and the account that shared it otherwise, as CloudKit
  names a zone by name and owner and GitHub names a repository by owner and name. Only a server makes such a zone,
  with `session.zone(named:owner:)`, since only it knows who owns what.

`Zone.default` is `Zone("Default")`, an ordinary named zone. A server should map it onto a zone of its own with that
name, never onto a service's built-in default, such as CloudKit's `_defaultZone`, which cannot be shared or fetched by
change token.

A zone without an owner encodes as its bare name, so `Local`'s `"work"` is stored with `"zone":"work"`, and one shared
from another account as `{"name": "work", "owner": "..."}`. A server that maps zones onto its own reads both:

```swift
func zoneID(for zone: Zone) -> CKRecordZone.ID {
    CKRecordZone.ID(zoneName: zone.name, ownerName: zone.owner ?? CKCurrentUserDefaultName)
}

func zone(for id: CKRecordZone.ID, in session: Database<CKRecordServer>.Session) -> Zone {
    session.zone(named: id.zoneName, owner: id.ownerName == CKCurrentUserDefaultName ? nil : id.ownerName)
}
```

References never cross zones: a reference lives in the zone of the value holding it. A server that maps zones onto
its own, such as CloudKit record zones, keeps every value and its references in the same one.

When the server learns that a zone is gone, it calls `delete(zone:)`. When the server lost a zone the app still has,
such as after the user reset their data, it calls `rebase(zone:)`, so every value in it is sent again as new. The app's
own `delete(zone:)` in a transaction deletes each value as a deletion to send. Removing the zone itself on the server is
the server's own method.

## Tokens

A token is the server's bookmark, such as a `Date`, a cursor or a serialized `CKSyncEngine.State`. Only the server
knows what it means. The database saves each one under a key the server picks, such as one per zone or per database.

- **Save a page's token with the page.** Merge the rows and save the token in one `session.transaction`, so a fetch
  that stops partway resumes after the last page saved.
- **`nil` means fetch everything.** `token(for:)` returns `nil` on the first sync, after `deleteAll()`, after a switch of
  servers, and when a saved token no longer decodes, such as after the server changed its `Token` type. The database
  logs the last case.
- **`tokens()` lists every key**, such as to find a zone the server no longer lists.
- **A token may hold more than a cursor.** `Token` is one type per server, so a server needing several kinds, such as
  a cursor and an archived share, uses an enum or `Data`.
- **Tokens belong to the server type.** The database saves them under the server's type name, such as
  `CKRecordServer/private`. A token is never read by another server, and finding another server's tokens is how the
  database knows a file changed servers. Renaming the server type therefore looks like a switch, and every value is
  sent again.
- **Save a token as soon as anything synced.** A file whose server synced but saved no token cannot be told apart from
  one that never synced, so a later switch keeps that server's tags.

`deleteAll()` deletes every row and every token, such as after the user signed out. `rebaseAll()` leaves tokens alone,
for the server to save or delete.

## Fetching

```swift
struct NotesServer: SyncableServer {
    typealias Token = String   // the service's change cursor
    typealias Tag = Int        // the service's version of each record

    let service: NotesService   // the server's own HTTP client

    func fetchChanges(into session: Database<NotesServer>.Session) async throws {
        var cursor: String? = try session.token()
        while true {
            let page: NotesService.Page = try await service.changes(since: cursor)
            // Each record's value snapshot, and a reference snapshot for each reference folded into it.
            let snapshots: [Database<NotesServer>.Snapshot] = try decode(page.records, using: session.schemas)
            try session.transaction { batch in
                for snapshot in snapshots {
                    batch.merge(snapshot: snapshot)
                }
                for removed in page.removals {
                    batch.delete(id: Database<NotesServer>.Snapshot.ID(type: removed.type, id: removed.id, zone: removed.zone))
                }
                batch.save(token: page.cursor)
            }
            guard page.hasMore else { return }
            cursor = page.cursor
        }
    }
}
```

**Fetch hands back references as reference snapshots.** The database reads a relationship only from reference
snapshots, never from a value's JSON. A server that keeps relationships its own way, such as a `CKRecord.Reference`
field or a foreign key column, merges one reference snapshot for each reference it finds there, with the id and JSON
it was sent, and calls `delete(id:)` for each one the service no longer has. A reference kept only as a field is
invisible to the app.

`merge(snapshot:)` does all the work of meeting local changes:

- A snapshot without JSON is a removal.
- JSON equal to the local value, such as our own upload coming back, ends the pending change without merging.
- Otherwise the server's JSON becomes the base and local changes merge on top. Types and properties that conform to
  `Mergeable` settle their own conflicts, and the side modified later wins the rest, or the local change when either
  `modified` is missing.
- JSON that is not an object is dropped, but its tag is kept.

## Sending

```swift
    func sendChanges(from session: Database<NotesServer>.Session) async throws {
        let pending: [Database<NotesServer>.Snapshot] = try session.pending()
        // Parents before children, so a note's folder exists before the note and both ends before their references.
        // Removals go the other way, children first.
        let byType: [String: [Database<NotesServer>.Snapshot]] = Dictionary(grouping: pending, by: \.id.type)
        let order: [String] = ["Folder", "Note", "Tag", "Reference"]
        let saves = order.flatMap { byType[$0, default: []] }.filter { $0.json != nil }
        let removals = order.reversed().flatMap { byType[$0, default: []] }.filter { $0.json == nil }
        // Types the server does not know, such as a newer version's, go last.
        let rest = byType.filter { !order.contains($0.key) }.values.flatMap(\.self)
        for chunk in (saves + removals + rest).chunked(into: 400) {   // the server's own slicing
            // A removal has no JSON, so only its id goes, and only the rest become records.
            let records: [NotesService.Record] = try encode(chunk.filter { $0.json != nil }, using: session.schemas)
            #if DEBUG
            try validate(records, against: chunk, using: session)   // while the server is built
            #endif
            let results: [NotesService.Result] = try await service.upload(records, removing: chunk.filter { $0.json == nil }.map(\.id))
            try session.transaction { batch in
                for (snapshot, result) in zip(chunk, results) {
                    switch result {
                    case .accepted(let version):
                        batch.rebase(snapshot: Database<NotesServer>.Snapshot(id: snapshot.id, json: snapshot.json, tag: version))
                    case .conflict:
                        break   // stays pending: the next fetch merges, the next sync sends again
                    case .refused:
                        batch.revert(id: snapshot.id)
                    }
                }
            }
        }
    }
```

Order and batch size are the server's: `pending()` hands over every pending snapshot, and the server groups, orders and
slices them as its service needs.

- **Rebase with the snapshot as it was sent**, never with the current value. The database compares them, and anything the
  app changed during the upload stays pending for the next sync.
- **Leave out a conflict.** It stays pending, the next fetch merges the server's value with its new tag, and the next
  sync sends it again. `sync()` fetches before it sends for exactly this reason.
- **Refused for good** means `revert(id:)`, which puts back the last synced value, or deletes a value that never
  synced. A refusal that the app's next edit might fix, such as a record too large, is `save(failure:for:)` instead,
  so the server can skip that value until the app saves it again, and the app can show why.
- **The server lost a value** means `rebase(id:)`. The value is sent again as new.
- `transaction` returns each snapshot it could not rebase. Those stay pending: send them again only after they change.

## Servers that sync on their own

A server built on an engine that schedules its own work, such as `CKSyncEngine`, implements `start(session:)`:

- **Keep the session.** It is a `Sendable` struct and does not keep the database alive. Once the database is released,
  each call throws `DatabaseError.closed`.
- **Observe the app's changes** with `session.observe(_:)`. A transaction whose `author` is `nil` is the app's. The
  server's own writes carry its type name.
- **Read what is already pending as it starts.** Rows can become pending while no observer was listening: in an
  earlier launch, or when the file was taken over from another server as it opened. Enqueue `session.pending()` in
  `start(session:)`, and use `fetch(pending:)` when the engine asks for a batch by id.
- **Never call `sync()` or `refresh()` from inside the server.** Both wait for the server's own work to finish, so the
  call never returns.

## References and relationships

The app never sees a reference as a value. It declares `@Reference` and `@References` properties, a context's
`insert(_:into:at:)`, `remove(_:from:at:)` and `delete` add and remove references, and every fetch reads them back
into those properties. A server sees the other side. A holder's JSON never contains its references, and every
reference is a snapshot of its own, of type `"Reference"`. They are the one kind of snapshot whose meaning a server
has to know, because every reference and every relationship lives in them.

A reference is **one-sided** when nothing on its target answers it, and **two-sided**, a **relationship**, when a
property on the target answers it with `from:`. Both are stored the same way.

### A reference snapshot

These types make three references:

```swift
struct Folder: Codable, Identifiable {
    var id: String
    @References(to: Note.self, deleteRule: .cascade) var notes: References<Note>
}

struct Note: Codable, Identifiable {
    var id: String
    @Reference(from: \Folder.notes) var folder: Reference<Folder>    // answers Folder.notes: a one-to-many relationship
    @References var tags: References<Tag>                            // answered by Tag.notes: a many-to-many relationship
    @References var related: References<Note>                        // answered by nothing: one-sided
}

struct Tag: Codable, Identifiable {
    var id: Int
    @References(from: \Note.tags) var notes: References<Note>
}
```

Putting note `n1` in folder `f1`, tagging it `1` and relating it to `n2` stores the folder, the notes and the tag as
`{"id":"f1"}`, `{"id":"n1"}`, `{"id":"n2"}` and `{"id":1}`, with no references in them, and these three reference
snapshots:

```json
{"id": "05DCC2FD-A08F-C4EB-F402-9BBB27585C96",
 "source": {"type": "Folder", "path": "notes", "id": "\"f1\""},
 "target": {"type": "Note", "path": "folder", "id": "\"n1\""},
 "timestamp": "01A2517B-A621-7569-AA33-97FADCE62A81"}

{"id": "186BD060-E03C-2BE3-FA89-B1684769B8BB",
 "source": {"type": "Note", "path": "tags", "id": "\"n1\""},
 "target": {"type": "Tag", "path": "notes", "id": "1"},
 "timestamp": "01A2517B-A61F-7191-A315-F2E06E43F5A6"}

{"id": "53312F2C-7D23-2DB7-3D91-28FCD7CE8BF2",
 "source": {"type": "Note", "path": "related", "id": "\"n1\""},
 "target": {"type": "Note", "id": "\"n2\""},
 "timestamp": "01A2517B-A624-74BC-9DAD-75F9A491B63E"}
```

- **`source`** is the side whose property has no `from:`: the property another one answers, such as `Folder.notes`,
  or a one-sided reference, such as `Note.related`. `type` is its type's name, `path` its property, and `id` its
  `Identifiable.id` as stored JSON text, so a `String` id reads `"\"f1\""` and an `Int` id reads `"1"`.
- **`target`** is the value referenced. In a relationship, its `path` is the property that answers with `from:`, such
  as `Note.folder`. A one-sided reference's target has no `path`, since its type knows nothing of it.
- **`timestamp`** is when the reference was added, a version 7 UUID that sorts by time. It orders the references on a
  to-many side, oldest first, and it never changes.
- **`id`** is derived from the source, then the target. The same reference always has the same id, on every device,
  so two devices tagging one note with one tag make one snapshot, not two. A property that is its own other side, such
  as `@References(from: \Contact.self) var friends`, puts the side with the lesser id first, so either side makes the
  same reference. The snapshot's `Snapshot.ID` is that id, with type `"Reference"`, in the holder's zone.

### What a reference means

A reference snapshot stores no kind and no rule. The holders' schemas say both, and the database hands them to a server
whose `Schema` is `JSONSchema` as `session.schemas`. A server with its own `Schema` reads them from `JSONSchema(for:)`
in its `schema(for:)`. Each reference property appears under its name with an underscore,
which is never a key in the JSON:

```json
"_folder":  {"type": "string", "x-reference": "Note.folder: Reference<Folder>", "x-source": "notes"},
"_tags":    {"type": "array", "items": {"type": "integer"}, "x-reference": "Note.tags: References<Tag>"},
"_related": {"type": "array", "items": {"type": "string"}, "x-reference": "Note.related: References<Note>"}
```

- **`x-reference`** is the property as Swift declares it: `Reference<T>` holds one, and `References<T>` holds many.
- **`x-source`** is on the side with `from:`, naming the property it answers, or `"self"`.
- **`x-delete-rule`** is on the source side when it is `cascade` or `deleteOrphans`, and absent for `nullify`.

`session.relationships` reads all three for you, paired: each property, keyed as `"Note.tags"`, with the type it points
at, the property that answers it, if any, its `Relationship.Kind` and its `Relationship.DeleteRule`.

```swift
session.relationships["Folder.notes"]   // (target: "Note", inverse: "folder", kind: .oneToMany, deleteRule: .cascade)
```

Whenever a registered type has a reference property, the database also asks `schema(for:)` about the `Reference`
type, so `session.schemas["Reference"]` holds its schema and a server can refuse references as the database opens. No
registered type may be named `Reference`.

A property with `x-source`, or one that another property names in its `x-source`, is a side of a relationship, and the
two shapes make its kind. Many answered by one is one-to-many, one answered by one is one-to-one, and many answered by
many is many-to-many. Any other reference property is one-sided. A server that builds fields from schemas must skip
every `x-reference` property, since the value never holds it.

### What the database takes care of

- **Each reference merges on its own.** Two devices adding different tags to one note make two snapshots, so they
  never conflict. Removing a reference removes its snapshot. Two devices adding the same tag make one snapshot with two
  timestamps, and the merge keeps the later, since the timestamp is the reference's place in its list.
- **References never cross zones.** A reference lives in its holder's zone, with both of its values.
- **Delete rules run in the app.** A cascade or `deleteOrphans` reaches the server as ordinary removals of each value
  and each of their references, and `nullify` as removals of the references. A server needs no rules of its own. It may
  enforce one where its service does exactly what the app does, never one the app lacks, since that would delete what
  the app never deleted. CloudKit shows the limit: a `.deleteSelf` reference would cascade, but CloudKit allows at most
  750 of them pointing at one record, so a folder with more notes fails. A CloudKit server sends every reference
  with `.none`.
- **The database repairs references after each session transaction.** It deletes every reference of a value the server
  deleted, which catches one another device added while this one deleted the value, and where two devices each set
  one `@Reference`, such as a note's folder, it keeps the later reference and deletes the other. Every device makes the
  same choice. Both repairs are the app's own changes, so they sync.
- **Fetched order doesn't matter, within a fetch.** A reference may arrive before either of its values, and the
  database keeps it. Once `fetchChanges(into:)` returns, `sync()` deletes every reference whose value is missing, so a
  server returns only after everything it fetched is saved. A server that fetches on its own schedule gets the same
  cleanup at the next `sync()`.

### Presenting references to a service

A server may sync references in either of two ways.

**Flattened**, each reference snapshot as its own record or table row, such as a `Reference` record type. This is the
simplest, it keeps per-reference merging on the service, and it is what `CKRecordServer` does. A service with foreign
keys needs both values before a reference, so send references after values and remove them before values.

**Folded** into the records of the service's own design, such as a `folder` field on a note record or a `tags` list.
Then:

- **Round-trip each reference exactly.** Keep each reference's `id` and JSON, its `timestamp` included, inside the
  field. On every fetch of the holder's record, merge one reference snapshot for each entry, and call `delete(id:)`
  with the stored id of each entry the service dropped. The server never needs the database's rule for reference ids.
- **Send the holder whenever one of its references changes.** For each pending reference, find every reference of its
  holder with `session.fetch("Reference", where:in:)` and send the holder's record with all of them. Then rebase each
  reference snapshot with the record's new tag.
- **Merge lists yourself.** A folded to-many list gives up per-reference merging on the service: two devices adding
  different tags conflict on one record. Merge the two lists by reference id before saving.

## Assets

**Assets travel as file URLs.** A top-level property its schema marks `x-asset` reaches the server as a `file://` URL
string to a file in the database's asset folder. A server sends that file however it sends files. When it fetches one,
it downloads the file and merges the snapshot with that file's URL in the property. The database copies the file into its
folder during the transaction, so the server may delete its download once the transaction returns. A URL that is not
a readable file is kept as given and logged.

## Moving a file between servers

A file belongs to no server. `Database.defaultFile` is the same for every server, so an app can open it with `Local`
while it is built, then with a cloud server, and keep every value. As the file opens:

- **Another server's tokens** mean its tags and synced values are not this server's. They are dropped, every value
  becomes one that never synced, and a removal only the old server knew of is dropped with them. `Local` saves no
  tokens, and its values already wait to be sent, so a file moving from `Local` needs none of this.
- **Values in a zone shared from another account**, one with an `owner`, are deleted after such a switch, since the
  new server's account may not be the one it was shared with. The user's own zones are kept.
- **Values without a zone**, written before every zone had a name, move to `Zone.default`, keeping a value already
  there.

The server's first sync after a switch fetches everything, since it has no token, and then sends everything. A value
the server already holds merges with the local one on the way in, so it is not uploaded twice. A value deleted while
the file belonged to another server is not deleted on this one, so it comes back on the first fetch.

## Validating the round trip

A server that keeps values in its own form names that form as `Entity` and converts both ways:

```swift
extension NotesServer {
    typealias Entity = NotesService.Record

    func encode(_ snapshots: [Database<NotesServer>.Snapshot], using schemas: [String: JSONSchema]) throws -> [NotesService.Record] {
        …   // each value snapshot becomes a record, each reference snapshot a field of its holder's record
    }

    func decode(_ records: [NotesService.Record], using schemas: [String: JSONSchema]) throws -> [Database<NotesServer>.Snapshot] {
        …   // each record gives back its value snapshot and a reference snapshot for each reference in it
    }
}
```

Three rules make the conversion checkable:

- **`fetchChanges` and `sendChanges` go through `encode` and `decode`**, and nothing else turns a snapshot into an
  entity or back. A check of the two then checks what really syncs.
- **`encode` returns what the service will keep.** Where the service keeps less than a snapshot holds, the entity
  holds that much too: a CloudKit `Date` keeps milliseconds, so a `CKRecord` encode rounds dates. Then the check
  reports the loss before a real value meets it.
- **`decode` gives back reference snapshots**, however the entities hold references, since the database rebuilds
  relationships only from those. A removal has no JSON, so it never becomes an entity.

**`validate(roundTripsIn:)` checks every type.** It builds six samples of each registered type from its schema, in the
default zone and again in a zone named `"Sample"` when `Zone` can name one, with the values that most often change
on the way:

| Kind | Samples |
|---|---|
| Strings | empty, 1,500 characters, `"Zoe\u{0308}"` decomposed, emoji, quotes, backslashes, newlines, a leading underscore |
| Integers | `0`, `1`, `-1`, `2147483648`, `Int64.max`, `Int64.min`, within the type's bounds |
| Numbers | `0.1`, `-273.15`, `123456789.12345679`, `Double.greatestFiniteMagnitude` |
| Dates | `786543210.1234567` seconds since 2001, below the millisecond, and 1970 |
| Decimals | `0.1`, `12345678901234567890.123456789` |
| Collections | empty and full arrays, sets and dictionaries, a dictionary key in decomposed Unicode |
| Optionals | present and `null` |
| Assets | a file, and none |
| References | the first value of each type joined to one target, or three when the property holds many |

An `id`, and everything inside it, gets plain values, so each sample has its own address and the service's name rules
never refuse it. A sample its type cannot decode is tried again with the properties it cannot read left out, such as an
enum whose sample is no case, for the type's defaults to fill. One that still fails is left out, so every sample is a
value the app could write.

The samples go through `encode`, then `decode`, and each one that comes back is compared with the one sent as the app
reads them: decoded as `fetch` decodes, with missing keys filled, and encoded again. Key order, `1` against `1.0`, a
missing optional, the order of a set and a moved asset file do not count. A rounded date, a recomposed string, a lost
digit, a missing value and an extra one do. Tags are the server's, so they are not compared. Every disagreement is
one line of `DatabaseError.validation`, written as `JSONDifference` writes changes:

```text
{"id":"sample0","type":"Specimen"} ~ $.created: 786543210.1234567 → 786543210.123
{"id":"sample2","type":"Specimen"} ~ $.text: "Zoë" → "Zoë"
{"id":"4C6B…","type":"Reference"} did not come back
```

**`validate(_:against:using:)` checks one send.** It decodes the entities a send really makes and compares them with the
snapshots they came from, by the same rules, so real values are checked too. It decodes everything again, so run it
while the server is built, such as in debug builds.

**Nothing calls either on its own.** The server builder decides:

- A test calls `try database.validate()`, which runs `validate(roundTripsIn:)`. This is the first test to write.
- `start(session:)` can call `try validate(roundTripsIn: session)` and let the error out, so a server that disagrees
  never syncs.
- Overriding `validate(roundTripsIn:)` replaces the default, such as with a server's own samples.

When it reports a disagreement, change one side: the app's type, such as a date kept to the millisecond, or the
server's form, such as a date kept as a number field rather than the service's date type.

**What it cannot see** is the service itself. An entity the service changes after it stores it, such as a field it
trims, passes the check unless `encode` models the change. A fake service in memory that keeps entities as the real
one does closes that gap in tests.

## Errors and concurrency

- A server is `Sendable`. Keep mutable state in a `Mutex` or an actor.
- Throw whatever the server's errors are. `sync()` and `start()` wrap them as `DatabaseError.server`.
- Rethrow an error from the session as it is. It means nothing in that transaction was saved.
- `Session.transaction`'s `body` is synchronous. Do the network work before it, and only build the batch inside it.

## Testing a server

The `SwiftDatabaseTesting` library plays every way an app's data moves between devices against your server, so a
server is tested the same way as every other. Add it to your test target, conform your fake service to `SyncHarness`,
and run each `SyncScenario`:

```swift
import SwiftDatabaseTesting
import Testing

extension MyCloud: SyncHarness {
    /// A new device's server, which syncs with this fake service.
    func makeServer() throws -> MyServer { MyServer(service: self) }

    static func supports(_ fault: SyncFault) -> Bool {
        switch fault {
        case .offline, .account, .purge: true
        default: false
        }
    }

    func apply(_ fault: SyncFault, to device: MyServer) async throws {
        switch fault {
        case .offline(let isOffline): device.isOffline = isOffline
        case .account(let account): device.account = account
        case .purge: purgeEverything()
        default: break
        }
    }
}

@Test(arguments: SyncScenarios<MyCloud>.supported)
func syncs(_ scenario: SyncScenario) async throws {
    try await SyncScenarios(MyCloud(), types: [Note.self, Tag.self]).run(scenario)
}
```

Each scenario opens two databases in memory, A and B, whose servers `makeServer()` makes, works in a zone named for
the scenario, then checks what each device holds and that neither has anything left to send. A failure names each
problem, such as `B's Note "1" is titled "Hello", expected "Edited"`.

| Scenarios | What they check |
| --- | --- |
| `insert`, `edit`, `delete`, `bulk` | A's changes reach B, three hundred at once included. |
| `editsToDifferentKeys`, `laterEditWins` | Both devices edit one value and end with the same merge, the later edit winning on the same property whichever device syncs first, so the server must carry `Snapshot.modified`. |
| `editAgainstDelete` | One device deletes what the other edits, and both end the same. |
| `deleteZone` | Deleting a zone's values on A deletes them on B. |
| `asset` | An `@Asset` file reaches B with its bytes, and so does its replacement. |
| `addReference`, `removeReference`, `deleteFollowsRule` | References and the deletes their rules make reach B. |
| `redelivery` | Every change sent again, as after an expired token, changes nothing. |
| `offlineEdits` | Edits made while a sync fails go up once it works. |
| `accountSwitch`, `signOut` | A device holds only its account's values, and keeps what it made while signed out. |
| `purge`, `encryptedDataReset` | The user deleting everything deletes it on every device, and a service losing it gets it back from the devices. |
| `refusal` | A value refused for good keeps its `failure`, is not sent again until it changes, then syncs. |
| `roundTrip`, `roundTripThroughSync` | Samples of your `types` come back from `encode` and `decode`, then from B after a sync, as the app wrote them. |

A scenario needs the faults its `faults` lists, and `supported` leaves out each one whose faults your harness cannot
bring about, so start with none and add them as your fake grows. The round trips save samples only in the user's own
zones, since a zone another account shared exists only on its owner's server.

The library's `TestServer` is a server whose service lives in memory and plays every scenario. Use it to test an
app's sync without a service, or read it as a model of a server: it keeps a version for each record, accepts a save
only with the current version, and handles each fault as a real service reports it.

```swift
let cloud = TestServer.Cloud()
let phone = try Database(for: Note.self, server: cloud.makeServer(), file: nil)
let mac = try Database(for: Note.self, server: cloud.makeServer(), file: nil)
```

Beyond the scenarios:

- Test a switch: fill a file with `LocalDatabase`, then open the same file with your server and sync.
- Test a fetch that throws partway, then sync again, and check that it resumed from the last saved token.
- Test against the live service too. A fake proves the server handles each case, and only the service proves the fake
  behaves like it.

## Checklist

- [ ] `Zone` encodes the user's own zones as a bare string, and never changes its encoding.
- [ ] Every page's token is saved in the same transaction as its snapshots.
- [ ] `nil` from `token(for:)` fetches everything.
- [ ] Accepted snapshots are rebased as sent, with the server's new tag.
- [ ] Conflicts are left pending, and refusals are reverted or saved as errors.
- [ ] Snapshots without a schema, such as a newer version's, sync as plain JSON.
- [ ] A server that reshapes snapshots gives them back with the same id and JSON.
- [ ] `fetchChanges` and `sendChanges` convert only through `encode` and `decode`, and `encode` keeps only what the
      service keeps.
- [ ] `database.validate()` passes in a test, and so does every `SyncScenario` your harness supports.
- [ ] Saves go parents first and removals children first, where the service needs an order.
- [ ] `x-reference` properties never become server fields.
- [ ] References sync flattened, or folded with each one's id and JSON kept, so they round-trip exactly.
- [ ] The service enforces no delete rule the app lacks, and `fetchChanges` returns only once everything is saved.
- [ ] Asset files are uploaded and downloaded, and arrive as file URLs.
- [ ] An engine-based server enqueues `session.pending()` as it starts.
- [ ] The server type's name stays stable, since tokens are saved under it.
