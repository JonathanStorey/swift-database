# Building a SyncableServer

A `SyncableServer` is everything a `Database` knows about the place it syncs with. The database owns the SQLite file,
merging, drafts and queries. The server owns the network: what to fetch, what to send, in what order, and how to retry.
The two meet only through a `Database.Session`, which the app never sees.

This guide explains what the database expects of a server, the parts that are easy to get wrong, and how a file moves
from one server to another.

## The life of a server

1. **`Database.init(for:server:file:)`** calls `schema(for:)` once for each registered type. A throw fails the open.
2. **It takes over the file** if another server synced it, as [Moving a file between servers](#moving-a-file-between-servers)
   describes. This happens before the server sees anything.
3. **`start(session:)`** runs once, from the app's `database.start()` or the first `sync()`, and again only after it
   throws.
4. **`sync()`** calls `fetchChanges(into:)`, then `sendChanges(from:)`. Overlapping calls share runs, so ten calls at
   once sync at most twice.

`Local` is the smallest server there is. It names its zones and nothing else:

```swift
public struct Local: SyncableServer {
    public typealias Zone = String?
}
```

## The protocol at a glance

| Requirement | Default | Decide it when |
|---|---|---|
| `associatedtype Zone` | `DefaultZone` | The server groups values it shares or removes together. |
| `associatedtype Token` | `Never` | The server syncs at all. `Never` means it never does. |
| `associatedtype Schema` | `JSONSchema` | The server works out a record layout once per type. |
| `static var defaultZone: Zone` | `nil` where `Zone` is `ExpressibleByNilLiteral` | `Zone` is not optional. |
| `var mergeStrategy` | `.ours` | Conflicts should keep the server's side. |
| `func schema(for:) throws -> Schema` | the type's `JSONSchema` | The server must refuse a type it can never sync. |
| `func start(session:) async throws` | does nothing | The server syncs on its own schedule, such as `CKSyncEngine`. |
| `func fetchChanges(into:) async throws` | does nothing when `Token == Never` | Always, for a server that syncs. |
| `func sendChanges(from:) async throws` | does nothing when `Token == Never` | Always, for a server that syncs. |

Anything else a server offers, such as removing a zone on the server or sharing one, is a method on the server's own
type, not on the protocol.

## Rows

A server reads and writes `Database.Row`s:

- **`id: Row.ID`** is the value's address: its type's name (`"Note"`), its `Identifiable.id` as JSON, and its `zone`.
  The database stores it as canonical JSON, with sorted keys and `null` fields left out.
- **`json: Data?`** is the value, a JSON object. `nil` means a removal.
- **`tag: Data?`** is the server's version of the last synced value, such as an eTag or `CKRecord` system fields. The
  database never reads it.
- **`patch: JSONDifference?`** is read-only. On a pending row, its paths name every key that changed since the last
  sync, so a server can upload changed fields only. A value that never synced patches back to nothing, so its patch
  names every key.
- **`error: Data?`** is the server's own note about a refusal, saved with `save(error:for:)`.

The server builds the `Row.ID` of everything it fetches with `Row.ID(type:id:zone:)`. The type name must be the one the
app registered, which is a key of `session.schemas`.

**Not every row has a schema.** Link rows, which hold `@Reference` and `@References`, are rows of type `"Reference"`
with JSON like `{"id": …, "source": {…}, "target": {…}, "timestamp": …}`, and `session.schemas` has no entry for them. A
newer app version's types reach an older one the same way. A server must sync a row it has no schema for as plain JSON,
never drop it.

## Zones

`Zone` is how the app names a group of values, and it is part of every stored address. Its encoding is therefore
permanent: changing how a zone encodes orphans every value stored under the old text.

- `DefaultZone` means a server without zones. It encodes as `null`, which is stored as absent.
- An optional zone, such as `String?`, has `nil` as its default. Values in it are stored with no zone at all.
- Any other zone, such as `String` or a struct, names its own `defaultZone`.

**Encode the user's own zones as a bare string.** A value saved by `Local` in zone `"work"` is stored with
`"zone":"work"`. A cloud server whose zone in the user's own account also encodes as `"work"` keeps those values when
the app moves from `Local` to it. Only a zone that needs more, such as one shared from another account, should encode
as an object. Swift does the same for a `RawRepresentable` enum, which encodes as its bare raw value:

```swift
struct ZoneID: Hashable, Codable, Sendable {
    var name: String
    /// The record name of the zone's owner, or `nil` for the user's own zone.
    var owner: String?

    init(from decoder: any Decoder) throws {
        if let name: String = try? decoder.singleValueContainer().decode(String.self) {
            self.init(name: name, owner: nil)
        } else {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(name: try container.decode(String.self, forKey: .name), owner: try container.decode(String.self, forKey: .owner))
        }
    }

    func encode(to encoder: any Encoder) throws {
        if let owner {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(owner, forKey: .owner)
        } else {
            var container = encoder.singleValueContainer()
            try container.encode(name)
        }
    }
}
```

Links never cross zones: a link row lives in the zone of the value holding it. A server that maps zones onto its own,
such as CloudKit record zones, keeps every value and its links in the same one.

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
    typealias Zone = String?
    typealias Token = String   // the service's change cursor

    let service: NotesService   // the server's own HTTP client

    func fetchChanges(into session: Database<NotesServer>.Session) async throws {
        var cursor: String? = try session.token()
        while true {
            let page: NotesService.Page = try await service.changes(since: cursor)
            try session.transaction { batch in
                for change in page.changes {
                    let id = Database<NotesServer>.Row.ID(type: change.type, id: change.id, zone: change.zone)
                    batch.merge(row: Database<NotesServer>.Row(id: id, json: change.json, tag: change.version))
                }
                batch.save(token: page.cursor)
            }
            guard page.hasMore else { return }
            cursor = page.cursor
        }
    }
}
```

`merge(row:)` does all the work of meeting local changes:

- A row without JSON is a removal.
- JSON equal to the local value, such as our own upload coming back, ends the pending change without merging.
- Otherwise the server's JSON becomes the base and local changes merge on top. Types and properties that conform to
  `Mergeable` settle their own conflicts, and `mergeStrategy` settles the rest.
- JSON that is not an object is dropped, but its tag is kept.

## Sending

```swift
    func sendChanges(from session: Database<NotesServer>.Session) async throws {
        let pending: [Database<NotesServer>.Row] = try session.pending()
        let results: [NotesService.Result] = try await service.upload(pending)
        try session.transaction { batch in
            for (row, result) in zip(pending, results) {
                switch result {
                case .accepted(let version):
                    batch.rebase(row: Database<NotesServer>.Row(id: row.id, json: row.json, tag: version))
                case .conflict:
                    break   // stays pending: the next fetch merges, the next sync sends again
                case .refused:
                    batch.revert(id: row.id)
                }
            }
        }
    }
```

- **Rebase with the row as it was sent**, never with the current value. The database compares them, and anything the
  app changed during the upload stays pending for the next sync.
- **Leave out a conflict.** It stays pending, the next fetch merges the server's value with its new tag, and the next
  sync sends it again. `sync()` fetches before it sends for exactly this reason.
- **Refused for good** means `revert(id:)`, which puts back the last synced value, or deletes a value that never
  synced. A refusal that the app's next edit might fix, such as a record too large, is `save(error:for:)` instead, so
  the server can skip that row until the app saves it again.
- **The server lost a value** means `rebase(row:)` with a row that has neither JSON nor tag. The value is sent again as
  new.
- `transaction` returns each row it could not rebase. Those stay pending: send them again only after they change.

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

## Relationships and assets

**Links are rows.** A server syncs a link row like any other value, in its holder's zone. Delete rules run in the
app's context, so a cascade reaches the server as ordinary deletions and needs no server-side rule.

**A holder's schema names its links, but its JSON never holds them.** A `@References var tags` property appears in the
holder's `JSONSchema` as `_tags`, marked `x-reference`. A server that builds record fields from schemas must skip every
`x-reference` property.

**Assets travel as file URLs.** A top-level property its schema marks `x-asset` reaches the server as a `file://` URL
string to a file in the database's asset folder. A server sends that file however it sends files. When it fetches one,
it downloads the file and merges the row with that file's URL in the property. The database copies the file into its
folder during the transaction, so the server may delete its download once the transaction returns. A URL that is not
a readable file is kept as given and logged.

## Moving a file between servers

A file belongs to no server. `Database.defaultFile` is the same for every server, so an app can open it with `Local`
while it is built, then with a cloud server, and keep every value. As the file opens:

- **Another server's tokens** mean its tags and synced values are not this server's. They are dropped, every value
  becomes one that never synced, and a removal only the old server knew of is dropped with them. `Local` saves no
  tokens, and its values already wait to be sent, so a file moving from `Local` needs none of this.
- **Values without a zone** move to `defaultZone` when `Zone` is not optional, keeping a value already there.
- **Values in a zone `Zone` cannot decode**, such as one shared from another account, are deleted.

The server's first sync after a switch fetches everything, since it has no token, and then sends everything. A value
the server already holds merges with the local one on the way in, so it is not uploaded twice. A value deleted while
the file belonged to another server is not deleted on this one, so it comes back on the first fetch.

## Errors and concurrency

- A server is `Sendable`. Keep mutable state in a `Mutex` or an actor.
- Throw whatever the server's errors are. `sync()` and `start()` wrap them as `DatabaseError.server`.
- Rethrow an error from the session as it is. It means nothing in that transaction was saved.
- `Session.transaction`'s `body` is synchronous. Do the network work before it, and only build the batch inside it.

## Testing a server

- Open with `file: nil` for an in-memory database.
- Two databases with one fake server that keeps its records in memory are two devices. The package's own
  `CloudTests` work this way.
- Test a switch: fill a file with `LocalDatabase`, then open the same file with your server and sync.
- Test a fetch that throws partway, then sync again, and check that it resumed from the last saved token.

## Checklist

- [ ] `Zone` encodes the user's own zones as a bare string, and never changes its encoding.
- [ ] Every page's token is saved in the same transaction as its rows.
- [ ] `nil` from `token(for:)` fetches everything.
- [ ] Accepted rows are rebased as sent, with the server's new tag.
- [ ] Conflicts are left pending, and refusals are reverted or saved as errors.
- [ ] Rows without a schema, such as link rows, sync as plain JSON.
- [ ] `x-reference` properties never become server fields.
- [ ] Asset files are uploaded and downloaded, and arrive as file URLs.
- [ ] An engine-based server enqueues `session.pending()` as it starts.
- [ ] The server type's name stays stable, since tokens are saved under it.

## Critique and recommendations

Writing this guide, and comparing it with swift-record's `CKRecordServer`, the largest server built on the protocol so
far, turned up the following. Most of the protocol holds up well: a server implements two or three methods, owns every
policy, and writes only through one atomic transaction whose operations are named for the columns they change. The
hard parts of writing a server are the meanings above, not the API: rebasing as sent, saving a token with its page,
and never changing how a zone encodes. The gaps below run from what most protects the user's data to the least. None
is built yet.

1. **Deleting undecodable zones on every open is too eager.** The takeover runs each time the file opens, so an app
   update whose `Zone` decoder became stricter would quietly delete values at launch. A real switch of servers is
   almost always visible through another server's tokens, and `Local`'s string zones decode as any server's bare
   string zones. Delete only when another server's tokens were found, and otherwise log and keep the values.
2. **A registered type named `Reference` collides with the link rows.** Both are stored as type `"Reference"`, so the
   app's values and its links would be read as each other. `Database.init` should refuse that name, as it already
   refuses two types with one name.
3. **Link rows have no schema.** `schema(for:)` is never asked about them, and `session.schemas["Reference"]` is `nil`,
   so a server cannot describe them or refuse them as the database opens, and must special-case a row its own app
   version wrote. `CKRecordServer` falls back to an empty schema. Pass the link type through `schema(for:)` with the
   registered types, and include it in `session.schemas`.
4. **`pending()` returns every pending row, with its JSON, at once.** After a switch, that is the whole database.
   `CKRecordServer` reads all of it just to hand its engines a window of ids. Add
   `func pending(after id: Row.ID? = nil, limit: Int) throws(Error) -> [Row]`, in the order of the stored identifiers,
   so a server can page through pending rows. Rows a server leaves pending, such as conflicts, can't trap it on one
   page, since it pages by identifier rather than by what is still pending.

Documented above rather than changed:

- **The server's type name is its identity**, so renaming the type resends everything.
- **A server that synced but never saved a token** cannot be told from one that never synced.
- **Calling `sync()` or `refresh()` from inside the server never returns.**
- **A deletion made while the file belonged to another server** does not reach the earlier one when the app switches
  back, so the value returns on the first fetch.
