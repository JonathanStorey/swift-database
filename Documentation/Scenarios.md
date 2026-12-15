# Database scenarios

This guide follows the database through the situations an app meets, the everyday ones and the edge cases. Each
scenario says what the app does, the path the operation takes through the code, what comes out, and what could go
wrong or run faster. It covers the database, the context, the session a server writes through, and the SwiftUI
wrappers. What happens inside a particular server, such as CloudKit's engines and errors, lives with that server, as
swift-record's sync guide does for `CKRecordServer`.

Each scenario names the test that shows it, as `Suite.test` in `Tests/SwiftDatabaseTests`, or says that none does. A
scenario without a test is where a surprise is most likely to hide. Scenarios a server meets are told through what any
server hands the session, so `TestServer`, the in-memory cloud in `SwiftDatabaseTesting`, plays each one.

## Grades

Each scenario ends with a grade for how well the database handles it today.

**A** handles the scenario as it should, and needs nothing. **B** handles it, with a cost, a rough edge or a surprise
worth fixing. **C** can lose an edit, show the wrong values, or fail where it could succeed. **D** can stop the app,
corrupt the file or lose data for good. Every grade below A carries a recommendation, and [Recommendations by
priority](#recommendations-by-priority) gathers them at the end.

## How the pieces fit

Every value is one row of the `values` table, keyed by its zone, the zone's owner, its type's name and its id as
canonical JSON text. The row holds the value's JSON in `value`, what the server last held in `base` whenever the two
differ, the server's version in `tag`, the server's last refusal in `error`, and when the value last changed in
`modified`. A row with a `base` is pending. A value never synced has the base `null`, so it is pending from its first
save. References live in a table of their own, `references`, one row for each, with both ends in columns.

The app writes in two ways. `Database.transaction(_:)` collects a `Batch` of inserts, deletions and reference changes,
then `Database.apply(_:)` writes them in one SQLite transaction under the connection's `Mutex`. A `Context` keeps
drafts instead, each a `Draft` holding the value as the app changed it and the saved value it started from, and
`Context.save()` hands every changed draft to the same `apply(_:)` as an `editing` change, which merges it onto
whatever was saved since. A server writes through `Session.transaction(_:)`, whose operations merge, rebase, revert
and delete rows, in the same kind of transaction.

Every committed transaction goes to each observer as a `Transaction` naming its ids and its author, on the database's
own serial queue. Each context is one of those observers, so it rebases its drafts and tells the views that read what
changed.

## Opening a database

**Opening a file for the first time.** `Database.init(for:server:file:)` records a `JSONSchema` for each type, pairs
the relationships the schemas describe, asks the server for its own description of each type with `schema(for:)`, and
opens the file through `Connection.init(path:)`, creating the folder it lives in. `Connection.configure()` turns on
write-ahead logging, registers the collations and string functions predicates use, and creates the tables, their
indexes and the `snapshots` view. `adopt()`, `removeUnusedAssets()` and `updateIndexes()` follow, then
`PRAGMA optimize`. Tested by `DatabaseTests.createsTheTablesAndTheirIndexes` and
`DatabaseTests.createsMissingFolders`.\
**Grade: A.**

**Opening a file that cannot be opened.** A path inside a file, or a folder the app may not write, fails in
`sqlite3_open_v2` or in creating the folder, and `init` throws `DatabaseError.table` with `SQLITE_CANTOPEN`. Tested by
`DatabaseTests.reportsOpenErrors`.\
**Grade: A.**

**Opening the same file again after a relaunch.** Nothing about the types is stored, so the schemas are recorded
afresh from the types the app registers now, and every row is read through them. Tested by
`LocalDatabaseTests.keepsValuesAcrossRelaunch` and `DatabaseTests.keepsSchemasInMemoryOnly`.\
**Grade: A.**

**Opening a file written before the storage redesign.** Files from before December 10 kept a `patch` column and no
`references` table. Their migration was deleted on purpose, so `CREATE TABLE IF NOT EXISTS` keeps the old `values`
table, and the first statement that reads `base` fails. No shipped app holds such a file. Untested.\
**Grade: B.** Nothing needs building, but the documentation of `Database.init` still says values without a zone move
to `Zone.default` as the file opens, which describes that deleted migration. Drop the sentence.

**Opening an in-memory database.** A `nil` file opens `:memory:`, and asset files go to a folder of their own in the
temporary directory, which `deinit` removes. Tested by `DatabaseTests.opensInMemory` and
`AssetStorageTests.anInMemoryDatabaseRemovesItsFolder`.\
**Grade: A.**

**Opening through the `database(for:)` modifier.** `openedDatabase(for:server:...)` keeps one database for each
server, type list and file, so every scene and window shares it, sets `mainContext.autosave`, sets `autosync`, and
starts the server in a task. The type list is sorted for the key, so the order types are listed in never makes a
second database. Tested only by the app.\
**Grade: A.**

**The modifier failing to open the file.** When `Database.init` throws, the modifier hands the error to `onSetup` and
carries on with an in-memory database of the same types, so the app keeps running. Every value the user saves from
then on is lost when the app quits, and nothing on screen says so unless the app handles `onSetup`. Untested.\
**Grade: B.** Keep the fallback, since a crash at launch is worse, but have it also send the error to the context's
`onDatabaseError(perform:)` handler, and say plainly in `Setup.md` that an app must show `onSetup`'s failure to the
user.

**Two modifiers naming the same file with different types.** The second finds the file already open under another key
and fails with `SQLITE_CANTOPEN`, so it falls back to memory as above. Untested.\
**Grade: A.** A file has one set of types, and the error names the database already open.

**Two `Database` instances on the same file in one process.** Nothing stops the app opening a second instance itself,
such as one in a widget's timeline provider beside the modifier's. Each has its own connection and its own observers,
so a context on one never hears what the other commits, and its views go stale. Writes can also collide, as [Another
connection writing](#concurrency-processes-and-files) describes. Untested.\
**Grade: B.** Document one instance per file per process, and share it through a static the app owns.

## Registering types

**Registering a type.** `[any Codable.Type].schemas(_:)` records each type's `JSONSchema` under `String(describing:)`,
and `addingStorage()` adds a second name, such as `DataStorage_Note`, for its values stored under a key. Each type
also gets a `DefaultMerge` in `merges`, which knows its `Mergeable` properties and `Identifiable` elements. Tested by
`DatabaseTests.registersTypes`.\
**Grade: A.**

**Two types with one name.** `Library.Item` and `Store.Item` are both `Item`, so their values would share a schema and
a server's record type. `schemas(_:)` compares `String(reflecting:)` for each name and throws `DatabaseError.schema`
naming both. One type listed twice is the same type, so it opens. Tested by `DatabaseTests.twoTypesWithOneNameThrow`
and `DatabaseTests.oneTypeRegisteredTwiceOpens`.\
**Grade: A.**

**A type named `Reference`, or one whose name starts with `DataStorage_`.** Both names belong to the database, for
reference rows and for values stored under a key, so `init` throws `.schema`. Tested by
`DatabaseTests.aTypeNamedReferenceIsRefused` and `DataStorageTests.aTypeNamedAsStoredValuesAreIsRefused`.\
**Grade: A.**

**A type the server refuses.** `schema(for:)` throws, such as `CKRecordServer` refusing an `@Encrypted` property that
cannot be encrypted, and `init` throws `.server` with the server's own error. Tested by
`ServerSchemaTests.aTypeTheServerRefusesFailsTheOpen`.\
**Grade: A.**

**A type whose schema cannot be recorded.** Recording decodes placeholder values, so a type whose `init(from:)`
rejects them, or an enum with payloads that does not list its cases with `CaseIterable`, throws `.schema` naming the
type. Tested by `StoredShapeTests.anEnumThatDoesNotListItsCasesRefusesToOpen`.\
**Grade: A.**

**A type not registered at all.** `Context.insert(_:in:)` and `Batch.insert(_:in:)` stop the app with a precondition,
as SwiftData stops for a model missing from its schema, since no value of the type could ever be stored. Deleting one
by id still applies, and storing one under a key throws `.schema`. Tested by
`ContextTests.insertingATypeNotRegisteredStopsTheApp`, `SaveTests.appInsertsOfAnUnregisteredTypeStopTheApp`,
`SaveTests.appDeletesOfAnUnregisteredTypeStillApply` and `DataStorageTests.anUnregisteredTypeIsRefused`.\
**Grade: A.** A mistake caught the first time the code runs.

**A type registered once and dropped later.** Its rows stay in the file, a fetch of it is impossible since the app no
longer names it, and a server still syncs its rows as an unregistered type, every key in its plain JSON.
`Batch.delete(zone:)` still removes them. Tested by `SaveTests.anUnregisteredTypeAlwaysMerges`.\
**Grade: A.**

## Ids and identity

**A value's address.** `Snapshot.ID` holds the type's name, the id as canonical JSON text, and the zone.
`JSONRepresentation(identifier:)` encodes the id, and `text` writes it with sorted keys, no `null` fields and `/`
unescaped, so `42`, `"n1"` and a struct id each have one spelling, which is the `id` column itself. Tested by
`DatabaseTests.anIDIsItsStoredTextAndEncodesItsValue` and `LocalDatabaseTests.storesTheIdentifierAsSortedJSON`.\
**Grade: A.**

**A composite id.** A struct id encodes as an object, and sorted keys make `{"a":1,"b":2}` the same text however the
struct lists its properties, so a reference's end, which stores the same text, always matches. Tested by
`RelationshipReferenceTests.aCompositeIDDigestsTheSameInAnyKeyOrder`.\
**Grade: A.**

**An id that changes.** A model whose `id` is a `var`, or computed from other properties, makes a new row when it
changes, since the row is keyed by the id. The old value stays under the old id, with every reference it had. Swift
cannot stop it. Untested.\
**Grade: B.** Recommend `let id` in `Models.md`, and say that changing an id is a delete and an insert.

**The same id in two zones.** The zone is part of the key, so inserting a value into a second zone copies it, and the
copies change, sync and merge apart from then on. Tested by `LocalDatabaseTests.theSameIDLivesSeparatelyInEachZone`.\
**Grade: A.**

**Moving a value to another zone.** There is no move. The app deletes the value from one zone and inserts it into the
other, and each side syncs as any deletion and insert do. Its references do not follow, since references never cross
zones. Untested.\
**Grade: B.** A move is common enough, such as filing a note into a shared zone, that `Context.move(_:to:)`, which
deletes, inserts and re-adds the value's references in the new zone, would save each app writing the same steps.

**`Int` ids in the default order.** A fetch without `sortBy` orders by the `id` column, which is JSON text, so `Int`
ids come back as text sorts them: 1, 10, 100, 2, 9. Paging follows the same order, so the first page of three is 1, 10
and 100. Verified with a probe on Linux. Untested in the suite.\
**Grade: B.** Swift users expect `1, 2, 9, 10, 100`. Either order the default by the id as a value,
`ORDER BY id ->> '$'`, which sorts numbers by value and text by its bytes at the cost of a sort step, or document that
an unsorted fetch is ordered by the id's text and that an app wanting numeric order sorts by `\.id`.

**A `UUID` id.** It encodes as uppercase text, so the default order is the order of its hex digits, which matches
`UUID`'s own `<`. Untested.\
**Grade: A.**

**A `Date` id.** It encodes as seconds since 2001, a JSON number, so it round-trips exactly, and the default order is
again the text's, not the time's. Untested.\
**Grade: B.** The same recommendation as for `Int` ids.

**A `String` id typed by the user.** Any text is a valid id locally. Only a server's own rules, such as CloudKit's
limit to ASCII record names, restrict it. Untested.\
**Grade: A.** Locally, nothing to change. `Models.md` already recommends a `UUID` id with the text kept in a property.

## Writing with a transaction

**Inserting a new value.** `Batch.insert(_:in:)` encodes the value once with `JSONEncoder.canonical` and appends a
`.row` change. `apply(_:)` checks that the type is registered, and `store` finds no row, so for a type without assets
it writes the encoded text as `value` with the base `null`, building no tree. The value is pending from that moment.
Tested by `DatabaseTests.aNewValueStoresTheTextItsTreeWrites` and `SaveTests.appInsertIsPendingFromNothing`.\
**Grade: A.**

**Inserting over a saved value.** `store` builds a tree from the new JSON, adopts its asset files, keeps each
top-level key the type does not declare from the stored value, and keeps each synced key the type cannot read, with a
warning. It then writes the result pending against the synced value, or with no base when the two are equal. So an
older app never removes a newer app's key, and never writes its own shape over another version's. Tested by
`SaveTests.appEditKeepsTagAndMeasuresFromSynced`, `SaveTests.olderAppKeepsKeysItsTypeDoesNotDeclare`,
`SaveTests.appSavesKeepTheKeysTheAppCannotRead` and `OlderValueTests.anInsertKeepsKeysOfAnotherTypeAndSavesTheRest`.\
**Grade: A.**

**Inserting a copy read earlier.** A batch insert carries no base, so it is an upsert where the last writer wins. A
background job that fetches a value, changes it and inserts it overwrites any edit saved between its read and its
write, apart from the keys the type does not declare. This is the rule chosen when `Batch.update` was removed: a
transaction inserts new or imported values, and saved values are edited through a context, whose save merges.
`Batch.insert(_:in:)` and `Context.md` say so. Untested as a loss.\
**Grade: A.** Deliberate and documented.

**Inserting a value that has not changed.** `store` writes the row anyway. The value and base come out the same, but
`modified` moves to now, and the id joins the transaction, so every observer hears it, every context reads it again,
and each list of its type refreshes. A later `modified` also makes this device's side win a later conflict on the
value, though nothing changed. Verified with a probe on Linux. `SaveTests.appSavesAreIdempotent` shows the value, base
and tag stay the same.\
**Grade: B.** Compare the stored text with the new canonical text, which costs one string comparison since both are
canonical, and skip the write when they match, as `Context.insert(_:forKey:in:)` already does for a value under a key.

**Deleting a value.** `Batch.delete(_:in:)` appends a `.row` change without JSON. `apply` runs the delete rules
against what is saved, then `remove` deletes each row outright when it never synced, its base `null`, and otherwise
keeps it as a removal to send, its value `NULL` and its base the synced value. Tested by
`SaveTests.appRemovalOfUnsyncedValueDeletesIt` and `SaveTests.appRemovalOfSyncedValueLeavesDeletion`.\
**Grade: A.**

**Deleting a value that is not there.** `remove` names the id in the transaction before it looks for the row, so a
deletion of a missing or already deleted value writes nothing but is still delivered to every observer, and each
context reads the id and refreshes every list of its type. Found in the code.
`SaveTests.appRemovalOfAMissingOrDeletedValueDoesNothing` shows the row stays as it was.\
**Grade: B.** Name an id only when its row changed, as `ObserveTests.nothingChangedReportsNothing` already expects for
an empty zone.

**Deleting a value, then inserting it again before the deletion is sent.** The row holds a removal: its value `NULL`
and its base the synced value. The insert reads the current value as `null`, keeps the synced base, and stores the new
value pending against it, so the server receives an edit, not a deletion followed by a new value. Tested by
`SendTests.aRecreationDuringARemovalsUploadIsSentAsNew` for the case where the deletion is already in flight.\
**Grade: A.**

**A transaction whose body throws, or whose change fails.** `transaction(_:)` collects every change before writing, so
a body that throws writes nothing. A change that fails as it applies, such as a reference through a property that is
not a relationship, rolls back the SQLite transaction, so nothing is written either. Tested by
`LocalDatabaseTests.aTransactionSavesEverythingOrNothing`, `SessionTests.aBatchThatThrowsWritesNothing` and
`BatchReferenceTests.aReferenceThatCannotBeMadeThrowsAndSavesNothing`.\
**Grade: A.**

**Several changes to one value in one transaction.** Changes apply in the order they were made, each against what the
ones before it wrote, so an insert then a delete leaves the value deleted, and a delete rule sees the earlier inserts.
Tested by `SaveTests.appliesABatchInOrder`.\
**Grade: A.**

**A value holding `Double.nan` or an infinity.** `JSONEncoder` throws on a number JSON cannot hold, and
`Snapshot.init(_:zone:)` turns any encoding error into `preconditionFailure`, so the app stops at `Batch.insert` or
`Context.insert`. A user who divides by zero in a field the app saves can crash a shipped app, and so can any
`encode(to:)` that throws. Verified with a probe on Linux, which stopped with "precondition failure". Untested in the
suite.\
**Grade: D.** Keep the precondition for an unregistered type, which is a mistake in code, but treat an encoding error
as data: have the batch carry it so `transaction(_:)` throws a `DatabaseError`, and have `Context.insert` leave the
draft as it was, log the error and hand it to `onDatabaseError(perform:)`, with a runtime warning.

**A type that encodes as a single value.** A value must be a JSON object, so `Context.insert` and `apply` stop the app
with a precondition naming the type, the first time any value of it is saved. Tested by
`ContextTests.insertingAValueThatIsNotAJSONObjectStopsTheApp` and `SaveTests.appChangesThatAreNotObjectsStopTheApp`.\
**Grade: A.** A mistake caught the first time the code runs.

**A large import in one transaction.** Twenty thousand new values take about 200 ms in a Linux release build, written
through the new-value path and committed once. The transaction reaches observers as one `Transaction` naming every id,
which costs a context more than the write, as [A context following a large
transaction](#a-context-following-the-database) describes. Measured with a probe.\
**Grade: A.**

**Deleting every value in a zone.** `Batch.delete(zone:)` appends a `.zone` change, and `apply` selects every row in
the zone from the `snapshots` view, values stored under a key and references included, and removes each as the app
removes one, without walking delete rules, since everything in the zone goes. The zone itself stays, for the server's
own method to remove. Twenty thousand values take about 200 ms. Tested by `LocalDatabaseTests.removesOneZoneOnly` and
`ObserveTests.removingAZoneReportsEachValueInIt`.\
**Grade: A.**

## Reading values

**Fetching one value by its id.** `fetch(_:id:in:)` reads through `fetch(_:ids:in:drafted:)`, which asks `json(of:)`
for the row by its primary key, resolves its asset names to files, and decodes it with the holder and zone in the
decoder's `userInfo`, so each `@Reference` and `@References` property knows its address. A key an older version never
wrote is filled first. Tested by `LocalDatabaseTests.savesFetchesAndRemovesByID`.\
**Grade: A.**

**Fetching a value removed but not yet sent.** Its row holds `NULL`, and every read asks for `value IS NOT NULL`, so
it reads as missing, as it will once the server confirms. Tested by `SaveTests.appRemovalOfSyncedValueLeavesDeletion`.\
**Grade: A.**

**A stored value the type cannot read.** `decode` catches the error, warns, and returns `nil`, so `fetch` reads it as
missing and a list leaves it out. SQL still counts it, so `fetchCount` includes it, a page of `limit` values comes
back one short, and `Records.Collection.loadMore()` keeps asking for another batch, since the values loaded never
reach `totalCount`. The warning repeats on every read. Tested by
`LocalDatabaseTests.aValueTheTypeCannotReadIsFetchedAsMissing`.\
**Grade: B.** Warn once for each id in a launch, let `loadMore()` stop when a batch brings nothing new, and say in
`Context.md` that a count counts stored values, readable or not.

**Reading from the database while a context holds drafts.** `Database.fetch` reads only what is saved, so a background
read never sees another context's unsaved edits. Only the context itself lays its drafts over what it reads. Tested by
`ContextTests.aDraftIsReadBeforeTheDatabase`.\
**Grade: A.**

**Fetching several values by id.** A relationship's targets, and the drafts a context reads with them, are read in one
statement through `json(of:)`, which matches `(zone, owner, type, id)` against a `json_each` list, so one prepared
statement serves any number of ids, and the values come back in the order asked. Tested by
`ReferenceTests.referencesSortInTheOrderTheyWereAdded`.\
**Grade: A.**

## Queries

**A predicate SQLite runs.** `fetch(_:where:sortBy:offset:limit:in:)` hands the `Predicate` to `PredicateSQL`, which
writes it as a condition on `value ->> '$.key'`, binding each constant, inside one `SELECT` with the type written out,
so a partial index on the type applies. Only the rows that match are decoded. Tested by
`QueryTests.everyQueryMatchesSwift`, which compares each query with Swift's own `filter` over every value.\
**Grade: A.**

**A predicate SQLite cannot run.** A computed property or a method of the app's own has no SQL, so the translator
throws `DatabaseError.unsupportedPredicate` naming the part, rather than decode every value to run it in Swift. Tested
by `QueryTests.whatSQLiteCannotRunThrowsNamingIt`.\
**Grade: A.** The app fetches with what SQLite runs and filters the rest itself, as `Context.md` shows.

**Text compared as Swift compares it.** `==` uses the `SWIFT` collation and `contains`, `starts(with:)` and
`localizedStandardContains` are SQL functions that call the Swift methods, so `"é"` written as one character equals
`"e"` with a combining accent, exactly as in Swift. Each comparison crosses into Swift, which costs more than SQLite's
own byte compare, and only an `@Indexed` property's index, made in the same collation, serves it. Tested by
`QueryTests.aStringMethodRunsAsSwiftRunsIt`.\
**Grade: A.**

**A key older values lack.** A predicate on a property added in a later version reads a missing key as the value
`fetch` fills it with, through `COALESCE`, so `$0.isPinned == false` finds old values that never wrote the key, as
decoding them would. Tested by `QueryTests.aMissingKeyReadsAsFetchFillsIt`.\
**Grade: A.**

**Comparing `Decimal` values.** A `Decimal` is stored as JSON text, and `<` and its kin call the `decimal_compare`
function on the stored digits, so a price compares exactly past the 17 digits a `Double` keeps. No index serves it.
Tested by `DecimalPredicateTests.comparisonsMatchSwift`.\
**Grade: A.**

**Comparing a whole dictionary or struct.** Values and constants are both written with sorted keys, so `==` on a
dictionary or a struct compares canonical text, and it finds new values and edited ones alike. A `Set` encodes in no
fixed order, so comparing one is refused. Verified with a probe on Linux for dictionaries. Untested in the suite.\
**Grade: A.**

**A key path through a raw value.** `#Predicate { $0.kind.rawValue == "a" }` reads the stored property itself, since
an enum with a raw value is stored as that raw value. Tested by
`RawValueTests.aRawValueKeyPathReadsThePropertyItself`.\
**Grade: A.**

**A query through a context with drafts.** `Context.fetch` collects the changed drafts the query reads in
`changedDrafts(of:in:)`: values of the type, references touching it, and values of each type its relationships reach.
`Database.reading(_:_:)` writes them in under `SAVEPOINT drafts`, runs the one query, and rolls back, so paging,
counting and relationship tests over drafts are exact. Five hundred drafts add about 4 ms to a query. Tested by
`ContextTests.draftsShowInQueries`, `ContextTests.pagingMatchesSwiftOverTheDraftedValues`,
`ContextTests.aQueryOverDraftsLeavesNothingBehind` and `ReferencesTests.aPredicateTestsDraftedRelatedValues`.\
**Grade: A.**

**A relationship in a predicate.** `$0.tags.contains { $0.name == "Rock" }`, `$0.tags.isEmpty`, `$0.tags.count`,
`$0.folder?.id == id` and `$0.folder?.name == "Work"` are found by reading the key path on a placeholder value under
`Relationship.Address.reading`, then written as `EXISTS` and `count` subqueries over the `references` table through
its end indexes. A relationship of the related values cannot be tested. Tested by
`ReferencesTests.aPredicateReadsTheReferences`, `ReferencesTests.aPredicateTestsTheRelatedValues`,
`ReferencesTests.aPredicateComparesASingleValue` and `ReferencesTests.aRelatedValuesRelationshipCannotBeTested`.\
**Grade: A.**

**Paging with `offset` and `limit`.** A sorted query adds `LIMIT ? OFFSET ?`, so SQLite steps past the skipped rows
without decoding them. A value inserted before the offset between two pages shifts the next page by one, as any offset
paging does. `@Records` avoids that by loading a larger `limit` from the start each time. Tested by
`RecordsTests.loadMoreAsksForOneMoreBatchUntilEverythingIsLoaded`.\
**Grade: A.**

## Sorting and indexes

**Sorting by text.** `SortDescriptor(\.title)` uses `.localizedStandard` unless told otherwise, so on Apple platforms
the `ORDER BY` term carries `COLLATE LOCALIZED_STANDARD`, whose function compares with the comparator, and the list
sorts as Finder does. Linux has no localized comparators, so there the sort runs in Swift. Tested by
`IndexTests.aFilterOrSortByAnIndexedPropertyUsesItsIndex`.\
**Grade: A.**

**A sort SQL cannot express.** A sort by an enum, a `UUID`, a `Decimal`, a computed property, or a localized
comparator on Linux has no `ORDER BY` term, so every value the predicate accepts is decoded, sorted in Swift, and then
cut to the page. Each page, and each `@Records` batch, decodes them all again. Found in
`SortDescriptor.sql(on:schema:)`.\
**Grade: B.** Two of these have exact SQL orders. A `UUID` encodes as uppercase hex in byte order, so its text sorts
as `UUID`'s own `<` does, and a `Decimal` can sort through a collation built on `decimal_compare`. Add both, and leave
enums and computed properties to Swift.

**An `@Indexed` property.** `updateIndexes()` makes an index for each type, ordered by zone, the property and the id,
holding only that type's rows, and on Apple platforms a second one in `.localizedStandard` order. An index no longer
asked for is dropped as the database opens. Tested by `IndexTests.eachIndexedPropertyHasAnIndexByZone`,
`IndexTests.anIndexNoLongerAskedForGoesAndAChangedOneIsMadeAgain` and
`IndexTests.aListADictionaryOrAPropertyInsideOneCannotBeIndexed`.\
**Grade: A.**

**An index on a rarely true `Bool`.** SQLite chooses an index from `sqlite_stat1`, which keeps an average of rows per
value. A `Bool` true in 4 percent of rows averages half the table, so the planner scans instead. Measured on the
Chinook data in December.\
**Grade: B.** Say in `Models.md` that `@Indexed` serves properties with many distinct values, and that a rare flag is
better found another way, such as a reference to the few values that have it.

**The statistics after a large write.** A commit that changed 500 rows or more runs `PRAGMA optimize = 0x10002`, and
closing runs `PRAGMA optimize`, so the planner learns of an index soon after a seed or an import. Tested by
`IndexTests.aFilterOrSortByAnIndexedPropertyUsesItsIndex`.\
**Grade: A.**

**The device's locale or system changes between launches.** A localized index is named for the locale and the system
version it was built with, such as `Note.title localizedStandard en_US 26.1.0`, so a device that changes either
rebuilds it as the database opens. Every system update, even a point release, rebuilds every localized index once,
calling a Swift comparison for each step of the sort, on whatever thread opened the database. Untested.\
**Grade: B.** Measure the rebuild on a large file. If it costs seconds, open the database off the main actor in the
`database(for:)` modifier, or key the name on the major system version only.

**The locale changes while the app runs.** The collation functions read `Locale.current` on every comparison, but the
index was built in the old order. Until the next launch, rows written since land in the new order and a sorted list
shows a mix of both. No row goes missing, since a localized index serves only sorts. Untested.\
**Grade: B.** Capture the locale once when the connection opens, so the index and every query agree until the next
launch rebuilds it.

## Editing through a context

**Editing a saved value.** `Context.insert(_:in:)` encodes the value, and `write` opens its `Draft` from the saved
JSON, decoded and encoded again by the type so an unchanged value equals its base, then sets `ours`. Each view that
read a changed key is told. `save()` hands every changed draft to `apply(_:)` as an `.editing` change with its base,
which merges it under the lock onto whatever was saved since. Tested by `ContextTests.aDraftIsReadBeforeTheDatabase`,
`ContextTests.aSaveIsOneTransactionByTheApp` and `ContextTests.aSaveKeepsAChangeSavedSinceTheDraftOpened`.\
**Grade: A.**

**Inserting a value as it was saved.** The draft's `ours` equals its `base`, so `hasChanges` stays `false`, and
`save()` writes nothing. Tested by `ContextTests.nothingChangedWritesNothing` and
`RecordTests.anotherValueIsDraftedAsItIsAndAnUnchangedOneIsNoChange`.\
**Grade: A.**

**Saving back a value fetched from another zone without `in:`.** A value does not know the zone it came from, so
`context.insert(note)` for a note fetched from `"Work"` drafts a new copy in `Zone.default`, and the note in `"Work"`
keeps its old text. `insert(_:in:)` documents this. Tested by `ContextTests.everyCallWorksInTheZoneItNames`.\
**Grade: B.** An easy mistake in a detail view that edits a shared value. In a debug build, warn when an insert
without `in:` makes a new value in `Zone.default` whose id the context or the database holds in exactly one other
zone.

**A save that fails.** `apply(_:)` throws before committing, such as on a full disk, so nothing is written, and
`save()` throws before clearing the drafts, so every edit stays to be saved again. Tested by
`ContextTests.aFailedSaveKeepsEveryDraft`.\
**Grade: A.**

**Another save between an edit and its save.** The context follows the other save and rebases the draft: keys only the
other save changed are taken, and the draft keeps its own. `save()` then merges again under the lock, so a save that
lands between the follow and the write is kept too. Ours wins a key both changed. Tested by
`ContextTests.aSaveBetweenAnEditAndItsSaveIsMerged`, `QueryTests.oursWinsWhereBothChangedAKey` and
`QueryTests.aChangeSavedSinceToAnotherKeyIsKept`.\
**Grade: A.**

**Editing a value deleted elsewhere.** The context follows the deletion by setting the draft's base to `nil` and
keeping `ours`, so the save writes the value back as new, and a server sends it as new. An edit in progress brings the
value back. Tested by `ContextTests.anEditOfAValueDeletedElsewhereIsKept` and
`QueryTests.aValueRemovedSinceIsSavedAsEdited`.\
**Grade: A.** Deliberate: the user's typing is never thrown away.

**Rolling back.** `rollback()` drops every draft, tells each view what each draft had changed, and forgets every
change it could undo. Tested by `ContextTests.rollbackDiscardsEveryDraft` and
`ContextTests.rollbackRestoresWhatADeleteReached`.\
**Grade: A.**

**Two contexts editing one value.** Each holds its own draft. The first save writes, the second context follows it and
rebases, and the second save merges onto the first, ours winning where both changed a key. Tested by
`ContextTests.aSaveBetweenAnEditAndItsSaveIsMerged`.\
**Grade: A.**

**Deleting with a predicate.** `delete(_:where:in:)` fetches every value the predicate accepts, decoding each, then
deletes them one at a time, and each deletion fetches the value again and reads its references in a statement of its
own. Ten thousand matches make about twenty thousand reads on the main actor. Found in the code. Tested for its result
by `ContextTests.deletingWhatAPredicateAcceptsFollowsEachValuesRules`.\
**Grade: B.** Walk the delete rules for every match at once, reading the references of each round of values in one
statement, as `Database.references(of:)` already accepts a list, and skip the second fetch of each value.

**Deleting a whole zone through a context.** `delete(zone:)` reads every row of the zone once and opens a draft for
each, so the zone reads empty and the deletion can be undone or rolled back. Twenty thousand values took 334 ms on the
main actor, and the save 263 ms more, with every value's JSON held in memory in between. `Batch.delete(zone:)` took
about 200 ms for the same zone. Measured with a probe. Tested by
`ContextTests.deletingAZoneEmptiesItUntilRollbackOrSave`.\
**Grade: B.** Say in `Context.md` that a context's zone deletion holds every value until it saves, and that a large
zone the user need not undo is better deleted with `Batch.delete(zone:)`.

**A value inserted into a context then released unsaved.** The context's drafts live in memory, and nothing saves them
when it is released, as with `ModelContext`. Its follow task holds it weakly, so it stops following. Tested by
`ContextTests.aReleasedContextStopsFollowing`.\
**Grade: A.**

**The app quits or crashes with drafts.** `mainContext` saves `.whenInactive`, so leaving the app or quitting it
saves, but a crash while the app is active loses every edit since the last save. `.whenIdle(for:)` narrows that window
to the pause it waits for. Tested by `ContextTests.theAppBecomingInactiveSaves` and
`ContextTests.whenIdleSavesAfterAPause`.\
**Grade: A.**

**Showing whether a value is saved and synced.** `hasChanges` observes the drafts, and `isPending(_:in:)`,
`tag(of:in:)` and `failure(of:in:)` observe the value and read its row. A server's `rebase(snapshot:)`, which confirms
a send by moving the base and the tag, is left out of the transaction it commits, so no context hears it. A view
showing a "Not yet synced" badge from `isPending` keeps showing it after the server accepts the value, until something
else about the value changes, such as the server's next fetch bringing the record back. Verified with `TestServer` in
a probe: after a sync, `isPending` read `false` but its observer was never told. Tested for reads by
`TagTests.aValueIsPendingFromItsFirstChangeUntilTheServerAcceptsIt`, and for change only by
`TagTests.aContextHearsAValueBecomePending`. `SessionTests.aBatchIsObservedOnceAndARebaseNotAtAll` fixes the current
behavior.\
**Grade: C.** The documentation of `isPending` promises the view refreshes as the value syncs. Name rebased ids in the
transaction, marked so a context only notifies `.value(id)` for them without reading or rebasing drafts, or deliver
them in a separate list on `Transaction`, so a server's own observer can still skip them.

**Counting a value's references.** `context.fetchCount(note.tags)` counts the references without reading or decoding
any target, so it can count a target the type cannot read, or a reference whose target is missing, which
`context.fetch(note.tags)` leaves out. Tested by `ReferencesTests.fetchCountCountsWithoutDecodingAsFetchReads`.\
**Grade: A.** The same trade as `fetchCount` for values.

## A context following the database

**A transaction from elsewhere.** Every commit reaches each context's observer on the database's delivery queue, which
yields it to an `AsyncStream` that a task on the main actor reads. `mergeChanges(from:)` then tells each view that
read each id, reads each id's saved JSON in a statement of its own, and rebases any draft of it. Tested by
`ContextTests.aReadIsRefreshedWhenTheDatabaseChanges` and `ContextTests.aValuesReaderHearsOnlyThatValue`.\
**Grade: A.**

**A context following a large transaction.** Because `mergeChanges` reads every id singly, whether or not it has a
draft, the main context spent about 265 ms on the main actor following a 20,000-value import that took 235 ms to
write. Measured with a probe on Linux. Untested in the suite.\
**Grade: B.** Read only the ids the context holds drafts of, in one statement through `json(of:)`, and read the others
only when the context holds drafted references, which is what the reads are for. Views read again on their own once
told.

**An untouched draft.** A draft whose `ours` still equals its `base`, such as one opened by a reference, takes the
saved value. Tested by `ContextTests.anUntouchedDraftTakesTheSavedValue`.\
**Grade: A.**

**A drafted reference to a value deleted elsewhere.** The context drops it, unless it holds a draft of the value
itself, since the database deletes the saved references of a deleted value. Tested by
`ContextTests.aValueDeletedElsewhereLeavesNoReferences`.\
**Grade: A.**

**Waiting until the context shows a sync.** `refresh()` syncs, then queues a marker on the serial delivery queue and
waits for the context to reach it, so it returns only once every transaction the sync committed has been followed.
Tested by `ContextTests.refreshReturnsOnceTheContextFollowedEveryCommit`.\
**Grade: A.**

## Deleting and delete rules

**A `.nullify` property.** Deleting a value deletes every reference touching it, from either end, and nothing else, so
a deleted note's tags stay. Tested by `ContextTests.deletingANoteDeletesItsReferencesAndKeepsItsTags`.\
**Grade: A.**

**A `.cascade` property.** `Database.deletion(of:following:references:)` walks each cascade from the deleted value,
each value it reaches following its own rules, and a value reached twice is deleted once, so a cycle of cascades ends.
Tested by `ContextTests.deletingAFolderCascadesToItsNotesAndTheirReferences`,
`ContextTests.aOneToOneCascadeDeletesTheOtherSide` and `ContextTests.aChildOfTwoCascadingParentsGoesWithEither`.\
**Grade: A.**

**A `.deleteOrphans` property.** Each target becomes a candidate, deleted once no reference from outside the deletion
still touches it, checked again whenever the deletion grows, so a tag shared with a surviving note stays. Tested by
`ContextTests.deleteOrphansDeletesOnlyWhatNothingElseHolds`, `ContextTests.aRelationshipKeepsASharedTarget` and
`ContextTests.deleteOrphansFollowsACascadeAndWhatOnlyTheDeletedHeld`.\
**Grade: A.**

**A one-sided reference.** Its target has no property, so deleting the holder only deletes the reference, and deleting
the target removes it from the holder's list. Tested by `ContextTests.aOneSidedReferenceKeepsItsTarget` and
`ContextTests.aDeletedOneSidedTargetLeavesItsHolder`.\
**Grade: A.**

**A value related to its own type.** A friends list, one property that is its own other side, makes one reference row
whichever end adds it, and deleting a friend leaves every list. Tested by
`ContextTests.aPropertyThatIsItsOwnOtherSideReferencesBothValues` and `ContextTests.aDeletedFriendLeavesEveryList`.\
**Grade: A.**

**A batch and a context deleting the same value.** Both run `deletion(of:following:references:)`, the context over its
drafts and the batch over what is saved as it applies, so both delete the same values. Tested by
`ContextTests.aBatchDeletesWhatAContextDeletes`.\
**Grade: A.**

**A deep cascade.** The walk reads the references of each value it reaches in a statement of its own, cached so no
value is read twice. A folder tree of ten thousand descendants makes ten thousand reads, on the main actor for a
context. Found in the code.\
**Grade: B.** Walk one level at a time, reading the references of every value in the level in one statement.

**A delete rule that does not fit.** `.cascade` toward a value that others may also hold, such as through a one-sided
list or toward the many side of a relationship, fails the pairing as the database opens, with a message that suggests
`.deleteOrphans`. Tested by `RelationshipTests.aDeleteRuleThatDoesNotFitFailsThePairing` and
`RelationshipTests.deleteOrphansFitsAnyReference`.\
**Grade: A.**

## References

**Adding a reference from either side.** `context.insert(tag, into: note.tags)` and
`context.insert(note, into: tag.notes)` both find the pairing in `Database.reference(from:at:to:following:)` and write
one `Reference` row from the side without `from:`, so the two sides never disagree. Tested by
`ContextTests.addingFromEitherSideIsOneReference` and
`BatchReferenceTests.addingFromEitherSideIsOneReferenceAndInsertsBothValues`.\
**Grade: A.**

**Naming the property, not reading it.** The `@autoclosure` reads `note.tags` under the task-local
`Relationship.Address.reading`, and the macro's getter reports the address it was read from, so the call learns the
holder, its zone and the property. A model holds no references, so `note.tags` itself is always empty. A plain array,
`note.tags.first`, or an expression that reads two relationships throws `.schema`. Tested by
`ReferencesTests.aContextWritesThroughTheProperty`, `ReferencesTests.aReadOfNoPropertyThrows` and
`ContextTests.aKeyPathThatIsNotARelationshipThrows`.\
**Grade: A.**

**Reading a relationship outside a view or a context call.** Code such as an export that reads `note.tags.count`
directly gets `0`, since a model's relationships hold only their address. The documentation says so, and
`context.fetch(note.tags)` reads them. Tested by `ReferencesTests.aModelHoldsNoValuesButKnowsItsProperty` and
`ReferencesTests.withoutAContextAModelChangesNothing`.\
**Grade: A.**

**Pointing a to-one at another value.** A side that holds one value lets go of the one it held, so moving a note into
another folder removes its reference to the old folder in the same change, and a one-to-one does so at both ends.
Tested by `BatchReferenceTests.addingANoteToAnotherFolderMovesIt`,
`BatchReferenceIDTests.aToOneByIDReplacesWhatItHeld`, `ContextTests.aNoteIsInOneFolderFromEitherSide` and
`ContextTests.aOneToOneHoldsOneOnEachSide`.\
**Grade: A.**

**The order of a list.** Each reference carries a version 7 `UUID` timestamp, and a list reads in timestamp order,
ties broken by the target's id. Adding a reference already there keeps its place. Removing it and adding it again
moves it to the end. There is no way to move a value anywhere but the end, so a user-ordered list, such as a playlist
dragged into a new order, must remove and add again every value after the new position. Tested by
`ReferenceTests.referencesSortInTheOrderTheyWereAdded`, `ReferenceTests.referencesWithOneTimestampSortByTheTargetsID`,
`BatchReferenceTests.aReferenceAddedAgainKeepsItsPlace` and
`BatchReferenceTests.removingAndAddingAgainMovesAReferenceToTheEnd`.\
**Grade: B.** Say in `Models.md` that a list keeps the order values were added in, and that an order the user chooses
belongs in a property of the target, such as a position, sorted by the view.

**Adding a reference to a holder edited in the same breath.** The holder is saved only when the database or context
has none of it, so `note.title = "Groceries"` followed by `context.insert(tag, into: note.tags)` saves the reference
but not the title, and the same holds for an edited target. Found in the code of both `Batch` and `Context`. Untested.\
**Grade: B.** Say so with an example in `Models.md`: insert the edited value first, then relate it.

**Adding a reference to a value deleted earlier.** The target, or the holder, is saved as new when the database or
context has none of it, so relating a deleted tag brings it back, with the text the app passed. Found in the code.
`ContextTests.aNewFolderAndNoteAreReferencedInOneCall` shows the new-value side.\
**Grade: A.** The same rule as editing a value deleted elsewhere.

**Relating values in two zones.** References never cross zones, so `context.insert(tag, into: note.tags)` for a note
in `"Work"` and a tag fetched from `Zone.default` finds no tag in `"Work"` and inserts a copy of it there. The two
tags then change apart, and renaming one leaves the other. Verified with a probe on Linux.
`ContextTests.aReferenceFetchesItsTargetsFromItsOwnZone` shows a read keeps to the holder's zone.\
**Grade: B.** In a debug build, warn when relating copies a target into the holder's zone while another zone holds its
id, and say in `Models.md` that relating values copies the target into the holder's zone.

**Removing a value a list never held, from a `.deleteOrphans` property.** `Batch.remove(tag, from: note.tags)` removes
the reference whether or not it exists, then adds its ends to the values released, and once the transaction's changes
are written, each released target that nothing holds is deleted. A tag the note never held, and that nothing else
holds yet, such as one just created, is deleted. `context.remove` of the same tag writes no draft, since there is no
reference to remove, so the tag stays. Verified with a probe on Linux. Tested for a held tag by
`ReferencesTests.aBatchRemoveDeletesOrphansAtTheEndOfItsTransaction`.\
**Grade: C.** Release a reference's ends only when the reference was saved before the removal, which
`connection.holds` already answers, so the batch matches the context.

**Removing a reference from a `.deleteOrphans` property.** Both ends are checked once every change is written, so a
value moved within one save, removed from one holder and added to another, stays, and one nothing holds goes. Tested
by `ReferencesTests.removingFromADeleteOrphansPropertyDeletesWhatNothingHoldsAtSave`,
`ReferencesTests.aValueMovedWithinOneSaveStays` and
`ReferencesTests.pointingADeleteOrphansValueElsewhereLetsGoOfTheOldOne`.\
**Grade: A.**

**References by id alone.** `batch.insert(id:into:at:)` writes a reference without saving either value, for an import
that has only ids. A reference to a value that never arrives is left out of every read, counted by `fetchCount`, and
deleted only by `deleteDanglingReferences()`, which runs in `sync()`. A `LocalDatabase` never syncs on its own, so on
`Local` the reference stays for good. Tested by `BatchReferenceIDTests.anIDInsertsNoValue` and
`BatchReferenceTests.aReferenceWithoutItsValueIsDeletedAfterASync`.\
**Grade: B.** At the end of a transaction that used an id form, delete the references it added whose ends are missing,
or say in the documentation that the values must be saved in the same transaction.

**Reading a relationship by the holder's id.** `database.fetch(\Author.books, of: 1)` takes the id as
`some Encodable`, so `of: "1"` for an `Int` id compiles and silently reads nothing, since `"1"` is another id's text.
Verified with a probe on Linux. Tested for a matching id by `ReferencesTests.aHoldersRelationshipsReadByIDAlone`.\
**Grade: B.** Require `Holder: Identifiable` and take `of holderID: Holder.ID`, so the compiler catches it, as
`fetch(_:id:in:)` does.

**A to-one two references hold.** Two devices may each set a note's folder before either hears the other. A read shows
the newer, and a sync deletes the older, as [Through a server's session](#through-a-servers-session) describes. Tested
by `CloudTests.twoDevicesMovingANoteKeepTheLaterFolder`.\
**Grade: A.**

**Relating a value to itself through one property.** `Database.reference` throws `.schema` when the two ends would be
the same path, so `context.insert(note, into: note.related)` throws. Two notes may still refer to each other. Tested
by `ReferenceTests.aSelfRelationshipPointsAtTheOtherNote`.\
**Grade: A.**

## Zones

**Zone names.** `Zone("Work")` and the literal `"Work"` check CloudKit's rules, 1 to 255 ASCII characters not starting
with `_`, and stop the app on any other name, in every build, so a zone named from what a user typed, such as
`"Café"`, traps. `Zone.isValid(_:)` checks a name first. Names are case-sensitive, so `"Work"` and `"work"` are two
zones. Tested by `ZoneTests.namesFollowCloudKitsRules`.\
**Grade: A.** Name zones by an identifier, such as a `UUID`'s text, and keep what the user typed in a value.

**Each zone's drafts.** A context keys each draft by its full address, zone included, so one context edits values in
any number of zones, and `save()` writes them all in one transaction. Tested by
`ContextTests.eachZoneHasItsOwnDrafts`.\
**Grade: A.**

**The environment's zone.** `@Records`, `@Record` and `@DataStorage` read `databaseZone` from the environment unless
given `in:`, while context and database calls never read it. Tested by
`RecordsTests.aZoneReadsAndWritesThereAndTheDefaultZoneOtherwise` and `RecordTests.inNamesTheZoneOverTheEnvironments`.\
**Grade: A.**

**A shared zone.** A zone another user shared carries its owner, which only `Session.zone(named:owner:)` sets, and
encodes as `{"name":…,"owner":…}`, while the user's own zone encodes as its bare name. Tested by
`ZoneTests.aSharedZoneEncodesItsOwner` and `ZoneTests.aZoneOfTheUsersOwnEncodesAsItsBareName`.\
**Grade: A.**

**A value holding a zone.** An app may keep its chosen zone in a stored value. `Zone` is `JSONDefaultable`, so the
schema recorder and a missing key both read `.default`. Tested by `ZoneTests.aValueHoldingAZoneRegisters`.\
**Grade: A.**

## Values stored under a key

**Storing a value under a key.** `context.insert(_:forKey:in:)` and `@DataStorage` store the value as type
`DataStorage_<Type>` with the key as its id, so no query of the type reads it, and save it at once, never as a draft.
Writing the same JSON again writes nothing. Tested by
`DataStorageTests.aContextStoresAndDeletesAValueUnderAKeyAtOnce`,
`DataStorageTests.aStoredValueIsApartFromEveryQuery`, `DataStorageTests.keysArePerTypeAndZone` and
`DataStorageTests.theWrapperSavesAtOnceAndNeverDrafts`.\
**Grade: A.**

**A text field bound to `@DataStorage`.** Each keystroke is a transaction, a commit and a delivery to every observer,
and with autosync a sync once the typing pauses. In write-ahead logging with `synchronous = NORMAL`, a commit does not
wait for the disk, so a keystroke costs well under a millisecond. A stored value is never undone, as `@AppStorage`'s
isn't. Tested by `DataStorageTests.aReaderHearsOnlyItsKey`.\
**Grade: A.**

**References held by a stored value.** A stored value may hold one-sided references, not relationships, since its id
names nothing another value could answer. The value saves at once, but a reference added to it is a draft like any
other, so `rollback()` drops the reference and keeps the value. Tested by
`DataStorageTests.itHoldsOneSidedReferences`, `DataStorageTests.aRelationshipIsRefused` and
`DataStorageTests.onlyOneSidedReferencesAreHeldUnderAKey`.\
**Grade: A.**

**`@DataStorage` without a context.** Without a `database` modifier above it, as in a preview, it reads its default,
and a write goes nowhere, silently. `@Record`, `@References` and `@Reference` give a runtime warning in the same case.
`Records.Collection.insert(_:)` and `delete(_:)` are silent too. Tested by
`RecordsTests.withoutAContextThereIsNothing`.\
**Grade: B.** Give the same runtime warning for every write that has no context.

## Assets

**Saving a value with an `@Asset`.** `adoptingAssets` reads the file, names it for its bytes' `Checksum` as a `UUID`
string with `.asset`, copies it into the folder under a hidden name and renames it, and stores the name. The app's own
file is left in place. Tested by `AssetStorageTests.aSaveStoresTheFileNameAndCopiesTheFileIn`,
`AssetStorageTests.theNameIsTheChecksumAsAUUID` and `AssetStorageTests.yourFileIsCopiedAndLeftInPlace`.\
**Grade: A.**

**Saving a large asset.** The checksum and the copy run inside `store`, under the connection's lock and inside the
SQLite transaction, on the thread that saves, which is the main actor for a context. A 500 MB video blocks the
interface, and every read and write of the database, for as long as hashing and copying take. Found in the code.\
**Grade: B.** Adopt the files before taking the lock, then store the names, keeping the rule that a file is in the
folder before any committed value names it.

**The same bytes saved twice.** Both values name one file. Tested by `AssetStorageTests.theSameBytesShareOneFile` and
`AssetTests.assetsWithTheSameBytesDoNotConflict`.\
**Grade: A.**

**Saving a fetched value again.** Its URL already points into the folder, so it is stored by name without reading the
file. Tested by `AssetStorageTests.savingAFetchedValueAgainKeepsItsFile`.\
**Grade: A.**

**An asset file that cannot be read when the value is saved.** The URL is logged and kept as given, so the value names
a file outside the folder, such as a temporary file the system later clears, and a server refuses it once it is gone.
Tested by `AssetStorageTests.aMissingFileIsKeptAsGiven`.\
**Grade: B.** Hand the failure to `onDatabaseError(perform:)` as well, so the app can tell the user the attachment did
not save.

**Deleting a value with a large asset.** The file stays until the database next opens, or until a server deletes a
zone or everything, and a synced file stays while a base or a pending removal names it. Disk space comes back late.
Tested by `AssetStorageTests.reopeningRemovesFilesNothingNames` and
`AssetStorageTests.aSyncedFileStaysWhileARevertNamesIt`.\
**Grade: B.** After a commit that removed or replaced a row naming an asset, sweep unused files on a background task.

**Reading a value with assets.** `resolvingAssets(in:type:)` parses the stored JSON into a tree and prints it again to
turn each name into a file URL, on every read of a type with assets. Found in the code.\
**Grade: B.** Replace each name in the text directly. A name is a fixed-length `UUID` string, so its place can be
found without a tree.

**An asset below the top level.** No server can send a file inside a list or a nested struct, so the database refuses
the type as it opens. Tested by `AssetStorageTests.anAssetBelowTheTopLevelThrowsAtOpen`.\
**Grade: A.**

**Two processes and the asset sweep.** `removeUnusedAssets()` runs as a database opens. It reads the names committed
rows hold and deletes every other file, hidden partial copies included. It holds only its own process's lock, and in
write-ahead logging its read never waits for a writer. An app extension that has copied a file and not yet committed
the value naming it loses the file when the app opens in that moment, and its value then names a missing file. Found
in the code. Untested.\
**Grade: C.** Rare, since it needs a shared container and two processes, but it loses a file for good. Leave alone any
file changed in the last few minutes, or take SQLite's write lock with `BEGIN IMMEDIATE` around the sweep.

**Merging values with assets.** Assets merge by their files: the side that changed one keeps it, two different changes
conflict as any key does, and a `Mergeable` asset merges the bytes of all three files. Tested by
`AssetTests.anAssetKeepsTheSideThatChangedIt`, `AssetTests.differentDataConflicts` and
`AssetTests.aMergeableValueMergesTheBytesOfAllThreeFiles`.\
**Grade: A.**

## App versions and schemas

**A newer version adds an optional property.** An older app keeps the new key in its stored JSON. When it edits the
value, through a context or a batch, it keeps every key its type does not declare, so it never removes the new one,
and the value it sends holds it. When the device updates, the stored JSON already holds the key. Tested by
`SaveTests.olderAppKeepsKeysItsTypeDoesNotDeclare` and `SaveTests.undeclaredKeysStillMergeWithLocalChanges`.\
**Grade: A.**

**A newer version stops using a property.** The key stays in the stored JSON, so older versions still read it. Since
every save keeps keys the type does not declare, the newer app can never remove the old key either, and it stays in
every value for good. Tested by `SaveTests.appSavesKeepTheKeysTheAppCannotRead`.\
**Grade: A.** The cost is a few bytes a value, the price of never losing an older or newer version's data.

**A newer version adds a required property.** An older value lacks the key. `fetch` fills it with `false`, `0`, `""`,
`[]` or `[:]`, or with the type's own default when it conforms to `JSONDefaultable`, and predicates read the same
fill. A key nothing fills, such as a `Date`, still hides the value, so such a property needs a `JSONDefaultable`
default or to be optional. Tested by `OlderValueTests.fetchFillsKeysAnOlderVersionNeverWrote`,
`OlderValueTests.fetchFillsNestedValues`, `OlderValueTests.aTypeSuppliesItsOwnDefault` and
`OlderValueTests.onlyAMissingKeyIsFilled`.\
**Grade: A.**

**A newer version adds an enum case.** An older app's schema lists the cases it knows, so a key holding a new case
does not fit it, and the value reads as missing in that app. The key belongs to the version that wrote it: an insert
over the value keeps it as synced and saves the rest, and a server's value keeps its key while the rest merges with
local edits. So the older app never writes its own shape over the newer case. Tested by
`OlderValueTests.anUnknownCaseIsKept`, `SaveTests.aServerKeyOfAnotherShapeStaysAndTheRestMerges` and
`SaveTests.aLocalDeletionStandsAgainstAServerValueOfAnotherShape`.\
**Grade: A.**

**A newer version changes a property's type.** The key reads as another version's in the older app, so the value reads
as missing there, and the key keeps the other version's value on every save and merge while the rest of the value
changes as usual. Tested by `SaveTests.savesOlderAndNewerShapesOfARegisteredType` and
`OlderValueTests.aKeyOfAnotherTypeStaysAsTheServerSentItAndTheRestMerges`.\
**Grade: A.**

**Renaming a type, or changing its id's type.** A row is keyed by its type's name and its id's JSON, so `Note` renamed
`Memo`, or an `Int` id changed to a `UUID`, names different rows. The renamed app sees none of the old ones, which
stay in the file as an unregistered type's values and keep syncing, unread. Untested.\
**Grade: B.** Keep the rule: stored names and id types are kept for good, and an app migrates by reading old values
and inserting new ones. Say so in `Models.md` beside "Add a property in a later version".

## Undo

**Undoing and redoing an edit.** Each draft write registers its own undo with the context's `undoManager`, which
writes back the old JSON merged onto whatever the value holds by then, so a key changed since, such as by another
device, keeps that change. Writing it registers the redo. Tested by
`ContextUndoTests.undoPutsBackAnEditAndRedoMakesItAgain`.\
**Grade: A.**

**Undoing a delete that cascaded, or a zone deletion.** The manager groups the writes of one event, so one undo brings
back every value and reference the rules reached. Tested by `ContextUndoTests.oneUndoTakesBackAWholeCascade` and
`ContextUndoTests.oneUndoBringsBackADeletedZone`.\
**Grade: A.**

**Undoing after a save.** The undo is a change of its own, written by the next save, as in Core Data. `rollback()`
forgets every change it could undo, and a change that changes nothing is not recorded. Tested by
`ContextUndoTests.undoAfterASaveKeepsWhatWasSavedSince`, `ContextUndoTests.rollbackForgetsWhatItCouldUndo` and
`ContextUndoTests.aChangeThatChangesNothingIsNotRecorded`.\
**Grade: A.**

**Two windows sharing the main context.** `databaseUndo()` sets `mainContext.undoManager` to its window's manager when
the manager changes, and setting another manager removes every action the old one held for the context. With two
windows on a Mac or an iPad, the last window to set its manager holds every action, so Command-Z in the first window
does nothing and Command-Z in the second undoes the first window's edits. Found in the code. Untested.\
**Grade: B.** Give each window its own context with `databaseContext(_:)` when undo matters, and say so in
`SwiftUI.md`, or have `databaseUndo()` set the manager when its window becomes key rather than when the manager
changes.

**A second manager, or a released context.** Setting another manager, or releasing the context, leaves nothing to undo
in the old manager, since it holds the context unowned. Tested by
`ContextUndoTests.anotherManagerOrAReleasedContextLeavesNothingToUndo`.\
**Grade: A.**

## Autosave and autosync

**The main context saving on its own.** `mainContext` saves `.whenInactive`, when a window loses focus on iOS or
another app becomes active on the Mac, read from the system's own notifications, since a scene's phase misses the app
switcher. A context made by the app never autosaves unless asked. Tested by
`ContextTests.onlyTheMainContextAutosavesUnlessAsked` and `ContextTests.theAppBecomingInactiveSaves`.\
**Grade: A.**

**Saving after a pause.** `.whenIdle(for:)` restarts its wait with each draft write and saves once the edits pause,
and setting `autosave` to `nil` cancels a save that was waiting. Tested by `ContextTests.whenIdleSavesAfterAPause`,
`ContextTests.eachChangeRestartsTheWait` and `ContextTests.turningAutosaveOffCancelsAPendingSave`.\
**Grade: A.**

**An autosave that fails.** The drafts stay, the error is logged and handed to `onDatabaseError(perform:)`, and the
next trigger tries again. Tested by `ContextTests.aFailedAutosaveKeepsEveryDraftAndTriesAgain`.\
**Grade: A.**

**Syncing on its own.** `autosync` syncs once after a burst of app writes pauses, at once when the app leaves with a
change waiting, and when the app becomes active. The server's own writes never trigger a sync, a failed sync is tried
by the next trigger, and a server with nothing to sync, such as `Local`, never syncs on its own. Tested by
`AutosyncTests.aBurstOfChangesSyncsOnceAfterThePause`, `AutosyncTests.whatTheServerSavedNeverSyncs`,
`AutosyncTests.aChangeWaitingAsTheAppLeavesSyncsAtOnce`, `AutosyncTests.becomingActiveSyncs`,
`AutosyncTests.aFailedSyncIsTriedAgainByTheNextTrigger` and
`AutosyncTests.aServerWithNothingToSyncNeverSyncsOnItsOwn`.\
**Grade: A.**

## Observing changes

**An observer hearing each commit.** `observe(_:)` hands each committed `Transaction`, its ids and its author, to the
handler on the database's serial delivery queue, in the order the transactions committed, queued while the connection
was still held. A writer never runs a handler itself. Tested by `ObserveTests.eachAppWriteIsOneTransactionByTheApp`,
`ObserveTests.everyObserverHearsEveryTransaction`, `ObserveTests.aWriterNeverRunsHandlers` and
`ObserveTests.serverWritesNameTheServer`.\
**Grade: A.**

**A handler that reads and writes.** A handler may read and write the database, and its own write is delivered after
the transaction it is handling. Tested by `ObserveTests.aHandlerCanReadAndWriteInOrder`.\
**Grade: A.**

**A slow handler.** Every observer, every context included, shares the one delivery queue, so a handler that does
heavy work delays every later transaction for every observer, and so every view. Found in the code.\
**Grade: B.** Say in the documentation of `observe(_:)` that a handler should hand long work elsewhere.

**Releasing an observer.** The returned `Observer` removes its handler when released. Tested by
`ObserveTests.releasingTheObserverStopsIt`.\
**Grade: A.**

**A transaction that changed nothing.** An empty insert or the deletion of an empty zone reports nothing. Tested by
`ObserveTests.nothingChangedReportsNothing`.\
**Grade: A.** An unchanged insert and the deletion of a missing id still report, as [Writing with a
transaction](#writing-with-a-transaction) describes.

## SwiftUI wrappers

**A list with `@Records`.** The wrapper reads through the context in the environment and keeps what it read in a
`LastRead` held in `@State`. A body run asks again only for what changed: the whole list when its dependencies, which
values there are and the properties its predicate and sort read, changed, or else each value that changed, by its
stamp. Tested by `ContextTests.aViewsLastReadIsPatchedWhereOnlyValuesChanged`,
`ContextTests.aListHearsValuesComingAndGoing`, `ContextTests.aListHearsEditsToThePropertiesItFiltersOn`,
`ContextTests.aListHearsEditsToThePropertiesItSortsOn` and `RecordsTests.draftsAreLoadedInOrder`.\
**Grade: A.**

**The parent's body running again.** A parent's body makes the child's `@Records` anew, and each `init` stamps a new
`made` UUID, which keys what `LastRead` holds. So every run of the parent's body, such as for each keystroke in a
search field or a timer, fetches the child's whole list again, even when its predicate and sort are the same. Found in
the code. `WrapperShapeTests` builds the views but does not count reads.\
**Grade: B.** Key the read by what the query is: the predicate's SQL and arguments from `PredicateSQL`, the sort
terms, the batch size and the zone. An equal query then keeps what it read, and a changed one reads afresh.
`@State batches` should start over with a new key too, since a new search now keeps the batches the old one loaded.

**Loading more as the list scrolls.** With `batchSize:`, `$notes.loadMore()` asks for one more batch until everything
is loaded, counting in SQLite with the fetch. Tested by `RecordsTests.eachBatchAddsToTheValuesBefore`,
`RecordsTests.loadMoreAsksForOneMoreBatchUntilEverythingIsLoaded` and
`RecordsTests.aCountedPredicateLoadsAndCountsInSQLite`.\
**Grade: A.**

**A predicate SQLite cannot run in `@Records`.** The list shows nothing, with a runtime warning, as SwiftData's
`@Query` does. Tested by `RecordsTests.aPredicateSQLiteCannotRunShowsNothing`.\
**Grade: A.**

**Editing a row through `ForEach($notes)`.** Each row's `Binding` finds its value by id and drafts each edit, so the
row refreshes alone. Changing the id through a binding is refused with a runtime warning. Tested by
`RecordsTests.insertAndDeleteAreDrafts` and `ReferencesTests.eachValueIsABindingFoundByIdThatDraftsEdits`.\
**Grade: A.**

**A detail view handed a value.** `@Record var note: Note` shows the context's newest copy of the value with the
handed value's id, read again on every update, so a stale value handed over by a list or a route shows the latest
edit. The handed value shows only when the context has none. Tested by
`RecordTests.aStaleValueHandedOverShowsTheContextsNewest`, `RecordTests.aValueIsReadInItsZone` and
`RecordTests.aMissingValueIsObservedUntilItIsInserted`.\
**Grade: A.**

**Editing through `$note`.** Setting the value, or a key through `$note`, drafts an edit of the same id, and a new
value is inserted only once it changes, so opening an editor on a new note and closing it saves nothing. Tested by
`RecordTests.settingTheValueDraftsAnEdit`, `RecordTests.anEditOfTheSameValueIsDrafted` and
`RecordTests.aNewValueIsShownAndInsertedOnlyOnceItChanges`.\
**Grade: A.**

**A value deleted elsewhere while its view is open.** The view shows the handed value until it changes, and the first
change inserts it again. Tested by `RecordTests.aValueDeletedElsewhereShowsTheHandedValueUntilItChanges`.\
**Grade: A.**

**Setting another id.** `@Record` refuses with a runtime warning, since the view's identity is the value it was
handed, as `ForEach`'s bindings refuse it. Tested by `RecordTests.anotherIdIsRefused`.\
**Grade: A.**

**`@Record var note = Note()` as a default.** A default makes a new note with a new id each time the parent's body
makes the view, so the view starts over on an empty note, and a note the first keystroke inserted is left behind,
saved. Swift cannot tell this default from a value the parent hands in, since both use `init(wrappedValue:)`. The
rule, documented, is that a parent owns a new value in its `@State`, or in `sheet(item:)`'s, and hands it in.
Untested, since a test renders once.\
**Grade: B.** Keep the rule. In a debug build, warn when a view's handed id changes while the value this wrapper
inserted under the old id is still a draft no one else holds.

**`@Record` without a context.** The handed value shows, and a change goes nowhere, with a runtime warning. Tested by
`RecordTests.withoutAContextTheHandedValueShowsAndNothingChanges`.\
**Grade: A.**

**A view handed a model's relationships.** `_tags = note.$tags` hands the view the property's storage, the address,
and the view loads every target in one batched read, refreshing when the property's references or a shown target
change. A `@Reference`'s `binding` edits the target in place, points it elsewhere, or removes it with `nil`. Tested by
`ReferencesTests.aViewHandedTheModelsRelationshipsReadsThemLive` and
`ReferencesTests.aViewHandedTheModelsRelationshipReadsItLiveAndBindsIt`.\
**Grade: A.**

**Error handlers in two views.** `onDatabaseError(perform:)` sets the context's handler when its view appears and sets
it to `nil` when its view disappears. A sheet with its own handler that closes leaves the root view with none, so
every later autosave or wrapper error goes only to the log until the root view appears again. Found in the code.
Untested.\
**Grade: B.** On disappear, put back the handler that was set before, keeping a stack, or clear it only if it is still
this view's.

**Passing wrappers to a child view.** A child's memberwise `init` takes each wrapper type, so a parent hands
`Record(note)` or `note.$tags` straight through. Tested by
`WrapperShapeTests.childViewsTakeEachWrapperThroughTheirMemberwiseInit`.\
**Grade: A.**

## Through a server's session

A server writes only through `Session.transaction(_:)`, whose `merge`, `rebase`, `revert` and `delete` operations the
scenarios below follow. Each plays the same for any server, and `TestServer` in `SwiftDatabaseTesting` plays each as
two devices sharing one in-memory cloud. What a particular service adds, such as CloudKit's error codes, is that
server's own guide.

**A new value from another device.** `merge(snapshot:)` finds nothing stored, so the server's JSON becomes the value
and the base, and its tag is kept. Tested by `SaveTests.insertsServerValue` and
`CloudTests.aValueCreatedOnOneDeviceReachesTheOther`.\
**Grade: A.**

**An edit from another device, with no local changes.** The server's JSON replaces the value and becomes the base.
Tested by `SaveTests.replacesValueInSync`.\
**Grade: A.**

**An edit from another device, with local changes.** The database merges three ways: the base, the local value and the
server's. A key only one side changed takes that side. A key both changed is settled by its type, a `Mergeable` type
by its own rule, an array of `Identifiable` elements by `id` and a dictionary by key. Any conflict left takes the side
whose value was modified later, or the local side when either date is missing. The result stays pending against the
server's value, so only what differs from it is sent. Tested by `SaveTests.keepsChangesFromBothSides`,
`SaveTests.registeredTypesMergeByTheirMergeableRules`, `SaveTests.conflictsKeepTheSideModifiedLater`,
`SaveTests.conflictsKeepTheLocalChangeWithoutBothDates`, `CloudTests.editsToDifferentPropertiesBothSurvive` and
`CloudTests.conflictingEditsKeepTheLaterEdit`.\
**Grade: A.**

**Which edit is later.** `modified` belongs to the whole value, not to each key. A device that edits a note's title at
10:00 and its body at 10:05 has a value modified at 10:05, so its title beats another device's title edit made at
10:03. A device whose clock runs ahead wins every conflict it takes part in, and an unchanged insert also moves
`modified` forward. Found in the code. Untested.\
**Grade: B.** Keep the per-value time, which costs nothing per key. Say in `Merging.md` that the later save of the
value wins a conflicting key, not the later edit of that key.

**A value created on two devices with the same id.** There is no common base, so every key either side holds is
merged, and conflicts follow the same rule. Tested by `SaveTests.mergesWithAValueCreatedLocallyThatNeverSynced`.\
**Grade: A.**

**Our own upload coming back.** A fetch may return a value this device just sent. JSON equal to the stored value ends
the pending change without merging, so a counter that sums its changes never counts them twice. Tested by
`SaveTests.aServerValueEqualToOursEndsOurChangesWithoutMerging`, `CloudTests.itsOwnUploadComingBackChangesNothing` and
`CloudTests.repeatedIncrementsAreCountedOnce`.\
**Grade: A.**

**The same changes delivered twice.** A server may hand the same page again, such as after a fetch whose token it
never saved. The second merge finds the stored value equal to the server's JSON, so it changes nothing, and nothing is
sent. Played by `SyncScenario.redelivery`, run against `TestServer` in `SyncScenarioTests.testServerPlays`.\
**Grade: A.**

**Edits made while an upload is in flight.** The server confirms what it sent with `rebase(snapshot:)`, which moves
the base and leaves the value, so an edit made during the upload stays pending against what was sent and is sent next.
A removal made during the upload is sent next, and a value re-created during a removal's upload is sent as new. Tested
by `SendTests.anEditDuringTheUploadStaysPendingAgainstWhatWasSent`,
`SendTests.anIncrementDuringTheUploadIsNeverCountedTwice`, `SendTests.aRemovalDuringTheUploadIsSentNext` and
`SendTests.aRecreationDuringARemovalsUploadIsSentAsNew`.\
**Grade: A.**

**A removal from another device.** With no local changes the row is deleted. With local edits saved, the removal still
wins, as CloudKit applies a deletion without checking for changes. An edit still open as a draft in a context is kept,
and saved as new, as [Editing a value deleted elsewhere](#editing-through-a-context) describes. Tested by
`SaveTests.removesAServerValueByItsID`, `SaveTests.serverRemovalWinsOverLocalChanges` and
`CloudTests.aRemovalWinsOverAnEditWhenTheRemovalSyncsFirst`.\
**Grade: A.**

**A local removal against an edit from another device.** The local removal stands. The server's edit becomes the base,
and the removal is sent against its latest tag. Tested by `SaveTests.localDeletionStands` and
`CloudTests.aRemovalWinsOverAnEditWhenTheEditSyncsFirst`.\
**Grade: A.**

**A removal that arrives after the same value was created again here.** The value created here has no base, so the
server never had it, the removal is ignored, and the new value is sent. Tested by
`SaveTests.serverRemovalKeepsAValueTheServerNeverHad` and `CloudTests.aValueRemovedAndRecreatedReachesTheOtherDevice`.\
**Grade: A.**

**References after another device's changes.** A server's deletion never runs delete rules, since the device that
deleted the value ran them and sends what they deleted. `repairReferences(deleted:merged:)` deletes the references
touching each value the server deleted, and keeps only the newest reference on each side holding one value, and
`deleteDanglingReferences()` deletes, after each fetch, every reference whose value is missing. Each repair is the
app's own change, so it syncs. Tested by `BatchReferenceTests.aValueAServerDeletesLeavesNoReferencesWithoutAContext`,
`BatchReferenceTests.aReferenceWithoutItsValueIsDeletedAfterASync`,
`CloudTests.aTagAddedToANoteDeletedElsewhereGoesEverywhere`, `CloudTests.twoDevicesMovingANoteKeepTheLaterFolder`,
`CloudTests.bothDevicesAddingOneTagKeepTheLaterPlace` and `CloudTests.aMovedTagReachesTheOtherDevice`.\
**Grade: A.**

**A value that holds an asset.** The server hands the file's URL, the database copies it into its folder named for its
bytes, and the same bytes coming back are an echo. Tested by `AssetStorageTests.aServerValueIsAdopted`,
`AssetStorageTests.theSameBytesComingBackFromTheServerAreAnEcho` and
`AssetStorageTests.rowsForTheServerCarryFileURLs`.\
**Grade: A.**

**A value with keys this app does not declare, or cannot read.** Every key is stored, whatever the schema says, and an
unreadable local value gives way to the server's. JSON that is not an object keeps only its tag. Tested by
`SaveTests.storesValuesTheTypeCannotRead`, `SaveTests.serverWinsOverUnreadableLocalValues` and
`SaveTests.keepsOnlyTheTagOfServerBodiesThatAreNotObjects`.\
**Grade: A.**

**Sending a value again from scratch.** `rebase(id:)` and `rebase(zone:)` move the base to nothing, so the value is
sent again as new, such as after the server lost it, and a local removal is dropped since there is nothing to remove.
`revert` sets a value back to its base. Tested by `SessionTests.rebaseMovesTheBaseAndKeepsTheValue`,
`SessionTests.rebasingOntoNothingSendsAValueAgainAsNew`,
`SessionTests.rebaseAllSendsEveryValueAgainAsNewAndKeepsTheTokens` and `SessionTests.revertSetsTheValueBackToTheBase`.\
**Grade: A.**

**Tokens.** A server saves its change tokens by key in the same transaction as the page they belong to, so a fetch
that fails keeps every page saved before it, and an unreadable token fetches everything again. Each server keeps its
own. Tested by `SyncTests.savesEveryPageAndItsToken`, `SyncTests.aFailedFetchKeepsEveryPageSavedBeforeIt`,
`SyncTests.anUnreadableTokenFetchesEverything`, `SessionTests.tokensAreSavedAndDeletedByKey` and
`ServerSwitchTests.tokensAreKeptForTheServerThatSavedThem`.\
**Grade: A.**

**A value the server refused.** The server saves its `Failure` in the row, a context reads it with `failure(of:)` and
hears it change, and any later write clears it, since the server reads the value afresh. Tested by
`SessionTests.aFailureIsKeptUntilAnotherWrite`, `SessionTests.aContextReadsAFailureAndHearsItChange`,
`SessionTests.aFailureAnotherVersionCannotReadIsNone` and `SendTests.rejectedChangesStayPending`.\
**Grade: A.**

**A zone removed on the server, or everything wiped.** The session deletes the zone's rows, pending ones included, and
`deleteAll` deletes every row and token, such as for another account. Tested by
`SyncTests.aZoneRemovedOnTheServerIsRemovedHere`, `SessionTests.deleteAllDeletesEveryRowAndToken`,
`SyncTests.switchingAccountsRemovesEverything` and `AssetStorageTests.aServerDeletingEverythingRemovesTheFiles`.\
**Grade: A.**

**Switching to another server.** A file opened with another server than the one that last synced it treats every value
as new for the new server, keeps the old server's tokens under its own name, and deletes zones another account shared.
Tested by `ServerSwitchTests.aLocalFileIsSentWhole`, `ServerSwitchTests.anotherServerStartsOverWithEveryValue` and
`ServerSwitchTests.zonesAnotherAccountSharedAreDeletedWhenTheServerChanges`.\
**Grade: A.**

**Syncs that overlap.** A `sync()` called while one runs shares one more run, so a change saved during a run is sent
by the next, and each caller of a failed run gets its error. Every sync fetches before it sends. Tested by
`CoalescingTests.overlappingSyncsShareOneMoreRun`,
`CoalescingTests.aChangeSavedDuringARunIsSentByTheRunQueuedAfterIt`,
`CoalescingTests.everyCallSharingAFailedRunGetsItsError`, `SendTests.fetchesBeforeSending` and
`CloudTests.overlappingSyncsEndInSync`.\
**Grade: A.**

**Checking that a server keeps every value as it was.** `SyncScenarios` and the validation run the app's own types
through a server and back, and report a server that drops a date's milliseconds, recomposes Unicode, or loses a
reference. Tested by `SyncScenarioTests.appTypesRoundTrip`,
`ValidationTests.aServerKeepingDatesToTheMillisecondIsReported`, `ValidationTests.aServerRecomposingUnicodeIsReported`
and `ValidationTests.aReferenceThatDoesNotComeBackIsReported`.\
**Grade: A.**

## Concurrency, processes and files

**A background transaction while the main actor reads.** The database has one SQLite connection behind a `Mutex`, and
a transaction holds it from `BEGIN IMMEDIATE` to `COMMIT`. Every read takes the same lock, so a list scrolling on the
main actor waits for a background import to commit: about 200 ms for twenty thousand values, and seconds for a large
seed. Write-ahead logging would let a second connection read during the write. Found in the code.\
**Grade: B.** Open a second, read-only connection for reads that carry no drafts, which is most of what views read,
and say in `Context.md` that a long import is better split into transactions of a few thousand values.

**Another connection writing.** An app extension, a second `Database` on the same file, or any other SQLite connection
that holds the write lock makes this database's next write fail at once with `table(code: 5, "database is locked")`,
since the connection sets no busy timeout. A context query with drafts fails the same way, since its `SAVEPOINT`
writes, so a list with an unsaved edit goes blank with an error. A plain read still works. A failed context save keeps
its drafts, but a `@DataStorage` write is lost, and an autosave waits for the next trigger. Verified with two probes
on Linux. Untested in the suite.\
**Grade: C.** Call `sqlite3_busy_timeout(handle, 5_000)` in `Connection.init`, one line, so SQLite waits for the other
writer instead of failing.

**An app extension writing to the same file.** Observers live in one process, so the app never hears an extension's
commits. Its contexts and views show the old values until something else makes them read again. Found in the code.\
**Grade: B.** When the app becomes active, compare `PRAGMA data_version` with the value it last saw, and when it
changed, tell every observer that everything may have changed.

**A crash in the middle of a transaction.** SQLite rolls back a transaction that never committed when the file next
opens, so the database holds every transaction or none of it. A half-copied asset file has a hidden name, removed at
the next open. Tested by `LocalDatabaseTests.aTransactionSavesEverythingOrNothing`.\
**Grade: A.**

**Power lost after a commit.** With write-ahead logging and `synchronous = NORMAL`, a committed transaction survives
the app crashing, but the last few may be lost if the device loses power before the log reaches the disk. The file is
never corrupted. Untested.\
**Grade: A.** The usual trade for an app database.

**Many different statements.** Each connection keeps its prepared statements, up to 256, and clears them all when a
new one would pass that, so an app with many distinct predicates still runs. Tested by
`ConnectionTests.manyDifferentStatementsStillRun`, `ConnectionTests.aStatementThatFailedRunsAgain` and
`ConnectionTests.aStatementLeftUnreadReleasesTheTable`.\
**Grade: A.**

**Releasing a database whose main context was used.** The database holds `mainContext` and the context holds its
database, so once `mainContext` is read, the database is never released: its connection stays open, and an in-memory
database's asset folder stays on disk. A context made with `Context(_:autosave:)` and dropped lets the database go.
Verified with a probe on Linux. The `database(for:)` modifier keeps its database for the app's life anyway.\
**Grade: B.** Say in the documentation of `mainContext` that using it keeps the database for good, so code that opens
and closes databases, such as tests or one database per document, makes its own contexts.

**A full disk.** A write fails with `SQLITE_FULL`, the transaction rolls back, and the error reaches the caller, a
context's drafts staying. An asset that cannot be copied is kept as given. Untested.\
**Grade: A.**

## Recommendations by priority

Each recommendation names the scenario it comes from. The order within a grade puts first what most apps meet.

### D

**Encoding errors stop the app.** A `Double.nan`, an infinity, or any `encode(to:)` that throws reaches a
`preconditionFailure` in `Snapshot.init`. Have `transaction(_:)` throw and `Context.insert` refuse with a logged error
and a runtime warning, keeping the precondition only for unregistered types. From [Writing with a
transaction](#writing-with-a-transaction).

### C

**No busy timeout.** Another connection's write lock fails this database's writes, and its context queries with
drafts, at once. Set `sqlite3_busy_timeout` in `Connection.init`. From [Concurrency, processes and
files](#concurrency-processes-and-files).

**A batch removal of a reference never held deletes the target.** Under `.deleteOrphans`, `Batch.remove` releases the
ends whether or not the reference existed. Release them only when it was saved. From [References](#references).

**`isPending` and `tag(of:)` miss the server's confirmation.** A rebase is left out of its transaction, so a sync
badge never clears. Name rebased ids for contexts to notify without reading. From [Editing through a
context](#editing-through-a-context).

**The asset sweep of one process deletes another's file.** Skip recently changed files, or sweep under SQLite's write
lock. From [Assets](#assets).

### B

**The main context reads every id of a large transaction.** Read only the drafted ids, in one statement. From [A
context following the database](#a-context-following-the-database).

**`@Records` reads its whole list again whenever its parent's body runs.** Key the read by the query itself, and reset
the batches with it. From [SwiftUI wrappers](#swiftui-wrappers).

**Reads wait for background writes.** Add a read-only connection for reads without drafts, and document splitting long
imports. From [Concurrency, processes and files](#concurrency-processes-and-files).

**`Int` and `Date` ids come back in the order of their text.** Order an unsorted fetch by the id's value, or document
the text order. From [Ids and identity](#ids-and-identity).

**An unchanged insert writes, and a deletion of a missing value reports.** Skip both when the row would not change.
From [Writing with a transaction](#writing-with-a-transaction).

**`fetch(\Author.books, of:)` accepts an id of any type.** Take `Holder.ID`. From [References](#references).

**Values copy silently between zones.** Warn in debug builds when a context relates or inserts a value into one zone
while another zone holds its id, and document that relating copies the target. From [References](#references) and
[Editing through a context](#editing-through-a-context).

**`UUID` and `Decimal` sorts run in Swift.** Sort both in SQL. From [Sorting and indexes](#sorting-and-indexes).

**Large assets are hashed and copied under the lock, read through a tree, and removed late.** Adopt files before the
lock, replace names in the text, and sweep after commits that drop an asset. From [Assets](#assets).

**Deletions read references one value at a time.** Walk delete rules a level at a time, and delete a predicate's
matches in one walk. From [Editing through a context](#editing-through-a-context) and [Deleting and delete
rules](#deleting-and-delete-rules).

**Undo and error handlers follow the last window or view.** Give each window its own context, or set the manager when
its window becomes key, and restore the previous error handler on disappear. From [Undo](#undo) and [SwiftUI
wrappers](#swiftui-wrappers).

**Writes without a context are silent.** Warn for `@DataStorage` and `Records.Collection` as the other wrappers do.
From [Values stored under a key](#values-stored-under-a-key).

**References by id can dangle on `Local` for good.** Delete them at the end of the transaction that added them. From
[References](#references).

**An app extension's commits go unheard.** Check `PRAGMA data_version` when the app becomes active. From [Concurrency,
processes and files](#concurrency-processes-and-files).

**Undecodable values make short pages and endless `loadMore()`.** Stop when a batch brings nothing, and warn once per
id. From [Reading values](#reading-values).

**Localized indexes rebuild after every system update and mix orders after a locale change.** Measure the rebuild, key
the name on the major version, and capture the locale at open. From [Sorting and indexes](#sorting-and-indexes).

**A failed open falls back to memory quietly.** Also send the error to `onDatabaseError(perform:)`, and say in
`Setup.md` to show `onSetup`'s failure. From [Opening a database](#opening-a-database).

**A move between zones takes several calls.** Add `Context.move(_:to:)`. From [Ids and identity](#ids-and-identity).

**Documentation.** Each of these needs only words: an `id` should be a `let` and changing it is a delete and an
insert, one `Database` per file per process, the stale migration sentence in `Database.init`, a large zone deletion
through a context holds every value, relating a value saves neither side's edits, a list keeps the order values were
added in, `@Indexed` serves properties with many distinct values, `observe(_:)` handlers share one queue,
`mainContext` keeps its database for good, the later save of a value wins a conflicting key, and renaming a type or
changing its id type is a migration the app writes. `@Record var note = Note()` could also get a debug warning. From
the scenarios above.
