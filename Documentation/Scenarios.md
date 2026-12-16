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
indexes and the `snapshots` view. `noteDroppedAssets()`, `adopt()`, `removeUnusedAssets()` and `updateIndexes()`
follow, then `PRAGMA optimize`. Tested by `DatabaseTests.createsTheTablesAndTheirIndexes` and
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
**Grade: A.** The documentation of `Database.init` no longer mentions the deleted migration.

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
then on is lost when the app quits, so the main context holds the error until a view sets `onDatabaseError(perform:)`,
and the first handler set hears it, even when the open failed before any view appeared. `Setup.md` tells the app to
show the failure to the user. Tested by `InvalidValueTests.anErrorCaughtBeforeAnyHandlerIsHeardByTheFirstOne`.\
**Grade: A.** The fallback keeps a crash at launch away, and the error reaches the handler that already shows the
app's other database errors.

**Two modifiers naming the same file with different types.** The second finds the file already open under another key
and fails with `SQLITE_CANTOPEN`, so it falls back to memory as above. Untested.\
**Grade: A.** A file has one set of types, and the error names the database already open.

**Two `Database` instances on the same file in one process.** Nothing stops the app opening a second instance itself,
such as one in a widget's timeline provider beside the modifier's. Each has its own connection and its own observers,
so a context on one never hears what the other commits, and its views go stale. Writes can also collide, as [Another
connection writing](#concurrency-processes-and-files) describes. Untested.\
**Grade: A.** `Setup.md` and `Database.init` say to open one instance per file per process and share it, and each
context hears the other instance's commits when the app next becomes active.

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
**Grade: A.** `Models.md` says an id is never reassigned, that changing one is a delete and an insert, and how to
declare a `let` id that `Codable` still decodes.

**The same id in two zones.** The zone is part of the key, so inserting a value into a second zone copies it, and the
copies change, sync and merge apart from then on. Tested by `LocalDatabaseTests.theSameIDLivesSeparatelyInEachZone`.\
**Grade: A.**

**Moving a value to another zone.** There is no move. The app deletes the value from one zone and inserts it into the
other, and each side syncs as any deletion and insert do. Its references do not follow, since references never cross
zones. Untested.\
**Grade: B.** A move is common enough, such as filing a note into a shared zone, that `Context.move(_:to:)`, which
deletes, inserts and re-adds the value's references in the new zone, would save each app writing the same steps.

**`Int` ids in the default order.** A fetch without `sortBy`, and every tie of a sorted one, orders a type whose id is
a number, such as an `Int` or a `Date`, by `id ->> '$'`, the id's value, and then by its text. Each such type has an
index on that value, made at open as `@Indexed` indexes are, so pages read in its order without sorting the type. So
`1, 2, 9, 10, 100` come in that order, and the first page of three is 1, 2 and 9. Tested by
`IndexTests.numberIDsComeInValueOrderReadThroughTheirIndex`.\
**Grade: A.**

**A `UUID` id.** It encodes as uppercase text, so the default order is the order of its hex digits, which matches
`UUID`'s own `<`. Untested.\
**Grade: A.**

**A `Date` id.** It encodes as seconds since 2001, a JSON number, so it round-trips exactly, and the default order is
the time's, as for an `Int` id. Tested by `IndexTests.numberIDsComeInValueOrderReadThroughTheirIndex`.\
**Grade: A.**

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

**Inserting a value that has not changed.** `store` compares the stored text with the new canonical text, one string
comparison since both are canonical, and writes nothing when they match. `modified` stays, so the value wins no later
conflict it did not earn, and the id stays out of the transaction, so no observer, context or list hears it. A context
save whose merge comes out as the saved value writes nothing the same way. Tested by
`ObserveTests.anUnchangedInsertAndADeletionOfNothingReportNothing` and `SaveTests.appSavesAreIdempotent`.\
**Grade: A.**

**Deleting a value.** `Batch.delete(_:in:)` appends a `.row` change without JSON. `apply` runs the delete rules
against what is saved, then `remove` deletes each row outright when it never synced, its base `null`, and otherwise
keeps it as a removal to send, its value `NULL` and its base the synced value. Tested by
`SaveTests.appRemovalOfUnsyncedValueDeletesIt` and `SaveTests.appRemovalOfSyncedValueLeavesDeletion`.\
**Grade: A.**

**Deleting a value that is not there.** `remove` names the id in the transaction only when it found a row to remove,
so a deletion of a missing or already deleted value writes nothing and reports nothing. Tested by
`ObserveTests.anUnchangedInsertAndADeletionOfNothingReportNothing` and
`SaveTests.appRemovalOfAMissingOrDeletedValueDoesNothing`.\
**Grade: A.**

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

**A value holding `Double.nan` or an infinity.** `JSONEncoder` throws on a number JSON cannot hold, as it does for
any `encode(to:)` that throws. `Snapshot.init(_:zone:)` turns the error into `DatabaseError.invalidValue`, whose
message names the type, the id and the key it failed at, such as `.ratio`. `Batch.insert` keeps the first failure, and
`transaction(_:)` throws it before saving anything, so the other values of the batch are not saved either. A relation
through `Batch.insert(_:into:)` throws at once. `Context.insert` leaves the draft as it was, so the last value that
encoded stays, logs the error with a runtime warning and hands it to `onDatabaseError(perform:)`. A relation through a
context encodes both sides before changing either. The precondition stays only for an unregistered type, which is a
mistake in code. Tested by `InvalidValueTests.aTransactionWithAValueJSONCannotHoldThrowsAndSavesNothing`,
`InvalidValueTests.aValueUnderAKeyJSONCannotHoldThrows`, `InvalidValueTests.aContextKeepsTheLastDraftAndReportsIt` and
`InvalidValueTests.relatingAValueJSONCannotHoldThrowsAndChangesNothing`.\
**Grade: A.** A user who divides by zero in a field the app saves sees an error, and the app keeps running.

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
for the row by its primary key, resolves its asset names to files, and decodes it with the source and zone in the
decoder's `userInfo`, so each `@Reference` and `@References` property knows its address. A key an older version never
wrote is filled first. Tested by `LocalDatabaseTests.savesFetchesAndRemovesByID`.\
**Grade: A.**

**Fetching a value removed but not yet sent.** Its row holds `NULL`, and every read asks for `value IS NOT NULL`, so
it reads as missing, as it will once the server confirms. Tested by `SaveTests.appRemovalOfSyncedValueLeavesDeletion`.\
**Grade: A.**

**A stored value the type cannot read.** `decode` catches the error, warns once for that value in a launch, and
returns `nil`, so `fetch` reads it as missing and a list leaves it out. SQL still counts it, so `fetchCount` includes
it and a page of `limit` values comes back one short. A `@Records` batch is always counted, so a short batch never
ends the loading early, and `Records.Collection.loadMore()` asks for another batch only while the batches read are
below `totalCount`, so it stops once every stored value was read. Tested by
`LocalDatabaseTests.aValueTheTypeCannotReadIsFetchedAsMissing` and
`RecordsTests.aValueTheTypeCannotReadNeitherEndsNorStallsLoading`.\
**Grade: A.** `count` stays below `totalCount` while the value cannot be read, as `Records.Collection` documents.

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

**A sort SQL cannot express.** A sort by an enum, a computed property, or a localized comparator on Linux has no
`ORDER BY` term, so every value the predicate accepts is decoded, sorted in Swift, and then cut to the page. Each
page, and each `@Records` batch, decodes them all again. A `UUID` sorts in SQL by its uppercase hex text, whose bytes
order as `UUID`'s own `<` does, and a `Decimal` by its exact text through the `DECIMAL` collation, which compares as
`Decimal`'s `<`. Tested by `IndexTests.uuidAndDecimalSortInSQLAsSwiftSortsThem`.\
**Grade: A.** An enum's cases and a computed property have no stored order, so Swift sorts them.

**An `@Indexed` property.** `updateIndexes()` makes an index for each type, ordered by zone, the property and the id,
holding only that type's rows, and on Apple platforms a second one in `.localizedStandard` order. An index no longer
asked for is dropped as the database opens. Tested by `IndexTests.eachIndexedPropertyHasAnIndexByZone`,
`IndexTests.anIndexNoLongerAskedForGoesAndAChangedOneIsMadeAgain` and
`IndexTests.aListADictionaryOrAPropertyInsideOneCannotBeIndexed`.\
**Grade: A.**

**An index on a rarely true `Bool`.** SQLite chooses an index from `sqlite_stat1`, which keeps an average of rows per
value. A `Bool` true in 4 percent of rows averages half the table, so the planner scans instead. Measured on the
Chinook data in December.\
**Grade: A.** `Models.md` says an index serves properties with many distinct values, and finds a rare flag through
references instead.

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

**Deleting with a predicate.** `delete(_:where:in:)` fetches every value the predicate accepts, once, then walks the
delete rules for every match together, reading the references of each level of the walk in one statement, and opens
every draft it needs in two reads, one for values and one for references. Five thousand matches holding tags with
`.deleteOrphans` took 8.8 s on the main actor before and take 0.5 s, measured with a probe on Linux. Tested by
`ContextTests.deletingWhatAPredicateAcceptsFollowsEachValuesRules` and
`ContextTests.aDeepCascadeAndAPredicateDeleteEveryLevelOnceAndUndoTogether`.\
**Grade: A.**

**Deleting a whole zone through a context.** `delete(zone:)` reads every row of the zone once and opens a draft for
each, so the zone reads empty and the deletion can be undone or rolled back. Twenty thousand values took 334 ms on the
main actor, and the save 263 ms more, with every value's JSON held in memory in between. `Batch.delete(zone:)` took
about 200 ms for the same zone. Measured with a probe. Tested by
`ContextTests.deletingAZoneEmptiesItUntilRollbackOrSave`.\
**Grade: A.** `Context.md` says the deletion holds every value until the save, and shows `Batch.delete(zone:)` for a
large zone the user need not undo.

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
a send by moving the base and the tag, puts the id in the transaction's `confirmed` rather than its `ids`, since the
value itself is unchanged. A context notifies `.value(id)` for each without reading the value or touching its draft,
so a "Not yet synced" badge clears the moment the server accepts the value. A server's own observer still skips them
by `author`. Tested by `TagTests.aValueIsPendingFromItsFirstChangeUntilTheServerAcceptsIt`,
`TagTests.aContextHearsAValueBecomePending`, `TagTests.aContextHearsTheServerAcceptAValue` and
`SessionTests.aBatchIsObservedOnceAndARebaseAsConfirmed`.\
**Grade: A.**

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

**A context following a large transaction.** `mergeChanges` tells each view that read a value the transaction names,
and each list of its type once, then reads in one statement only the values the context holds drafts of, and the
values its drafted references name, to see whether one was deleted. Each drafted reference is read by itself. Views
read again on their own once told. Following a 20,000-value import took the main context about 40 ms on the main
actor, down from 265 ms when it read every id singly. Measured with a probe on Linux. Behavior tested by
`ContextTests.aSaveBetweenAnEditAndItsSaveIsMerged`, `ContextTests.anUntouchedDraftTakesTheSavedValue` and
`ContextTests.aValueDeletedElsewhereLeavesNoReferences`.\
**Grade: A.**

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

**A one-sided reference.** Its target has no property, so deleting the source only deletes the reference, and deleting
the target removes it from the source's list. Tested by `ContextTests.aOneSidedReferenceKeepsItsTarget` and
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

**A deep cascade.** The walk goes a level at a time, reading the references of every value in a level, and of every
round of `.deleteOrphans` candidates, in one statement, so a tree reads once per level. A context then opens every
draft the deletion makes in two reads. A tree of ten thousand values four wide took 12.6 s through a context before
and takes 0.9 s, measured with a probe on Linux. A batch walks the same way. Tested by
`ContextTests.aDeepCascadeAndAPredicateDeleteEveryLevelOnceAndUndoTogether`.\
**Grade: A.** The save that follows deletes every never-synced value and reference of the run in one statement for
each table, and removes each synced one in turn as a removal to send, so saving those twenty thousand rows takes 0.7 s
where it took 3 s. Tested by `ContextTests.aSaveOfManyDeletionsDeletesTheUnsyncedAndKeepsTheSyncedToSend`.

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
source, its zone and the property. A model holds no references, so `note.tags` itself is always empty. A plain array,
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
**Grade: A.** `Models.md` says a list keeps the order values were added in, and that an order the user chooses belongs
in a property of the target.

**Adding a reference to a source edited in the same breath.** The source is saved only when the database or context
has none of it, so `note.title = "Groceries"` followed by `context.insert(tag, into: note.tags)` saves the reference
but not the title, and the same holds for an edited target. Found in the code of both `Batch` and `Context`. Untested.\
**Grade: A.** `Models.md` shows inserting the edited value first, then relating it.

**Adding a reference to a value deleted earlier.** The target, or the source, is saved as new when the database or
context has none of it, so relating a deleted tag brings it back, with the text the app passed. Found in the code.
`ContextTests.aNewFolderAndNoteAreReferencedInOneCall` shows the new-value side.\
**Grade: A.** The same rule as editing a value deleted elsewhere.

**Relating values in two zones.** References never cross zones, so `context.insert(tag, into: note.tags)` for a note
in `"Work"` and a tag fetched from `Zone.default` finds no tag in `"Work"` and inserts a copy of it there. The two
tags then change apart, and renaming one leaves the other. Verified with a probe on Linux. The warning is untested.
`ContextTests.aReferenceFetchesItsTargetsFromItsOwnZone` shows a read keeps to the source's zone.\
**Grade: A.** A debug build warns, naming the other zone, when relating saves the target as new while another zone
holds a value with its id, or a draft of one. `Models.md` says relating copies the target into the source's zone.

**Removing a value a list never held, from a `.deleteOrphans` property.** `Batch.remove(tag, from: note.tags)` asks
`connection.holds` whether the reference is saved, removes it, and adds its ends to the values released only when it
was. A tag the note never held, and that nothing else holds yet, such as one just created, stays, as it does after
`context.remove`. A reference added earlier in the same transaction counts as held, so removing it lets go of the
target. Tested by `ReferencesTests.aBatchRemoveOfAReferenceNeverHeldKeepsItsTarget` and
`ReferencesTests.aBatchRemoveDeletesOrphansAtTheEndOfItsTransaction`.\
**Grade: A.**

**Removing a reference from a `.deleteOrphans` property.** Both ends are checked once every change is written, so a
value moved within one save, removed from one source and added to another, stays, and one nothing holds goes. Tested
by `ReferencesTests.removingFromADeleteOrphansPropertyDeletesWhatNothingHoldsAtSave`,
`ReferencesTests.aValueMovedWithinOneSaveStays` and
`ReferencesTests.pointingADeleteOrphansValueElsewhereLetsGoOfTheOldOne`.\
**Grade: A.**

**References by id alone.** `batch.insert(id:into:at:)` writes a reference without saving either value, for an import
that has only ids. Once its changes are written, the transaction checks each reference it added by ids alone, two
primary-key lookups each, and drops one whose value was neither saved before nor in the transaction, with a runtime
warning, so the cost grows with the transaction, never the file. A reference a server delivers before its value waits
until `deleteDanglingReferences()`, which runs in `sync()`, deletes it if the value never came. Tested by
`BatchReferenceIDTests.anIDInsertsNoValue`,
`BatchReferenceIDTests.aReferenceByIDsWhoseValueTheTransactionNeverSavedIsNotKept` and
`BatchReferenceTests.aReferenceWithoutItsValueIsDeletedAfterASync`.\
**Grade: A.** An import saves its values and their references in one transaction, as `Models.md` says.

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
and a write goes nowhere, with a runtime warning naming the type and the key. `Records.Collection.insert(_:)` and
`delete(_:)` warn the same way, as `@Record`, `@References` and `@Reference` do. Tested by
`RecordsTests.withoutAContextThereIsNothing`.\
**Grade: A.** Every write without a context says so while the app runs in Xcode.

## Assets

**Saving a value with an `@Asset`.** `adoptedAssets` reads the file, names it for its bytes' `Checksum` as a `UUID`
string with `.asset`, copies it into the folder under a hidden name and renames it, and the write stores the name. The
app's own file is left in place. Tested by `AssetStorageTests.aSaveStoresTheFileNameAndCopiesTheFileIn`,
`AssetStorageTests.theNameIsTheChecksumAsAUUID` and `AssetStorageTests.yourFileIsCopiedAndLeftInPlace`.\
**Grade: A.**

**Saving a large asset.** `apply` and a server's `apply` call `adoptedAssets` before `write` takes the connection's
lock, so hashing and copying hold up no other read or write, though they still run on the thread that saves, the main
actor for a context. Under the lock, `store` takes each name found before and checks only that the file is still
there, so a file is in the folder before any committed value names it. When another database's sweep deleted it in
between, the file is copied again. Tested by `AssetStorageTests.aFileDeletedBeforeTheLockIsCopiedAgain`.\
**Grade: A.** A context saving a large video still waits on the main actor for the copy, which the app avoids by
saving such a value from a task with a transaction.

**The same bytes saved twice.** Both values name one file. Tested by `AssetStorageTests.theSameBytesShareOneFile` and
`AssetTests.assetsWithTheSameBytesDoNotConflict`.\
**Grade: A.**

**Saving a fetched value again.** Its URL already points into the folder, so it is stored by name without reading the
file. Tested by `AssetStorageTests.savingAFetchedValueAgainKeepsItsFile`.\
**Grade: A.**

**An asset file that cannot be read when the value is saved.** The URL is kept as given, so the value names a file
outside the folder, such as a temporary file the system later clears, and a server refuses it once it is gone. The
failure, and a copy that fails, reach `onDatabaseError(perform:)` as `DatabaseError.invalidValue` naming the file, so
the app can tell the user the attachment did not save. Tested by `AssetStorageTests.aMissingFileIsKeptAsGiven`.\
**Grade: A.**

**Deleting a value with a large asset.** Temporary triggers on the connection note the text of each row of a type with
assets that a write replaces or deletes, whichever path wrote it, a server's included. Last in that transaction,
`removeDroppedAssets` deletes each file those rows named that no row names now, so disk space comes back at once. A
changed row still naming its file keeps it without another read, and only a file still unaccounted for costs one read
of the rows naming assets. A synced file stays while a base or a pending removal names it, and a file a context's
undo can write back, such as that of a deletion just saved, stays until the context forgets its undo by rolling back
or going away. A file left behind by a crash is deleted at the next open. Tested by
`AssetStorageTests.replacingAFileDeletesTheOldOneAtOnce`, `AssetStorageTests.deletingAValueDeletesItsFileAtOnce`,
`AssetStorageTests.aFileAnotherValueNamesStays`, `AssetStorageTests.editingApartFromAFileKeepsIt`,
`AssetStorageTests.aContextSavingADeletionDeletesTheFile`, `AssetStorageTests.reopeningRemovesFilesLeftBehind`,
`AssetStorageTests.aSyncedFileStaysWhileARevertNamesIt` and
`ContextUndoTests.undoingASavedDeletionFindsItsFileUntilTheContextForgetsItsUndo`.\
**Grade: A.** The main context keeps its undo for the app's life, so a file deleted through it with undo on comes back
to the disk at the next launch.

**Reading a value with assets.** `resolvingAssets(in:type:)` walks the stored text once, byte by byte, and replaces
each string value at the top level whose key is an asset property and whose text is an asset name with the file's
URL, building no tree. A nested key of the same name and a string that only contains a name stay as they are. Tested
by `AssetStorageTests.onlyATopLevelAssetPropertyIsResolved` and `AssetStorageTests.aFetchResolvesTheNameToTheFile`.\
**Grade: A.**

**An asset below the top level.** No server can send a file inside a list or a nested struct, so the database refuses
the type as it opens. Tested by `AssetStorageTests.anAssetBelowTheTopLevelThrowsAtOpen`.\
**Grade: A.**

**Two processes and the asset sweep.** `removeUnusedAssets()` runs as a database opens. It reads the names committed
rows hold and deletes every other file, hidden partial copies included. The sweep takes SQLite's write lock, with
`BEGIN IMMEDIATE`, so it waits for an app extension in the middle of a save and then keeps the file the save
committed. A file another process copied in before taking its lock may go, and that save, checking under the lock,
copies it again. `removeDroppedAssets` deletes files while holding the same lock. Tested by
`AssetStorageTests.theSweepWaitsForAnotherConnectionsSave` and
`AssetStorageTests.aFileDeletedBeforeTheLockIsCopiedAgain`.\
**Grade: A.**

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
**Grade: A.** Stored names and id types are kept for good, and `Models.md` shows the migration an app writes.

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
the manager changes and again whenever its window becomes key on a Mac, or its scene active elsewhere, so each edit is
recorded in the window it was made in. Setting another manager leaves the old one's actions in place, the context
keeping each manager weakly, so Command-Z in the first window still undoes the first window's edits, merged onto
whatever changed since. A redo goes back to the manager that undid, and `rollback()` and releasing the context clear
every manager. Tested by `ContextUndoTests.eachWindowsManagerUndoesWhatWasDoneInItUntilTheContextIsReleased`.\
**Grade: A.** Two iPad scenes side by side are both active, so the last one tapped into after the other became
active records.

**A second manager, or a released context.** Setting another manager, or releasing the context, leaves nothing to undo
in the old manager, since it holds the context unowned. Tested by
`ContextUndoTests.eachWindowsManagerUndoesWhatWasDoneInItUntilTheContextIsReleased`.\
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
**Grade: A.** The documentation of `observe(_:)` says a handler hands long work to a task of its own.

**Releasing an observer.** The returned `Observer` removes its handler when released. Tested by
`ObserveTests.releasingTheObserverStopsIt`.\
**Grade: A.**

**A transaction that changed nothing.** An empty insert or the deletion of an empty zone reports nothing. Tested by
`ObserveTests.nothingChangedReportsNothing`.\
**Grade: A.** An unchanged insert and the deletion of a missing id report nothing either, as [Writing with a
transaction](#writing-with-a-transaction) describes.

## SwiftUI wrappers

**A list with `@Records`.** The wrapper reads through the context in the environment and keeps what it read in a
`LastRead` held in `@State`. A body run asks again only for what changed: the whole list when its dependencies, which
values there are and the properties its predicate and sort read, changed, or else each value that changed, by its
stamp. Tested by `ContextTests.aViewsLastReadIsPatchedWhereOnlyValuesChanged`,
`ContextTests.aListHearsValuesComingAndGoing`, `ContextTests.aListHearsEditsToThePropertiesItFiltersOn`,
`ContextTests.aListHearsEditsToThePropertiesItSortsOn` and `RecordsTests.draftsAreLoadedInOrder`.\
**Grade: A.**

**The parent's body running again.** A parent's body makes the child's `@Records` anew. The read is keyed by what
the query is: the predicate's condition and constants as SQLite runs them, the sort, the batch size and the zone. An
equal query, such as on each keystroke of an unrelated field or a timer, keeps what `LastRead` holds and reads only
what changed, and a changed query reads afresh. The batches loaded are kept with their query, so a new search starts
again from one batch. A predicate SQLite cannot run falls back to a key made with each `init`. Tested for the key by
`ContextTests.aQueryIsKeyedByWhatSQLiteRuns`. `WrapperShapeTests` builds the views but does not count reads.\
**Grade: A.**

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

**Error handlers in two views.** `onDatabaseError(perform:)` adds its view's handler to the context's list when the
view appears and removes that one handler when it disappears, and the last one in the list hears each error. A sheet
with its own handler that closes hands errors back to the root view's, and a pushed view whose parent disappears first
keeps its own. Tested by `InvalidValueTests.theLastViewShownHearsAndOneDisappearingHandsBack`.\
**Grade: A.**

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
10:03. A device whose clock runs ahead wins every conflict it takes part in. Found in the code. Untested.\
**Grade: A.** `Merging.md` says the later save of the value wins a conflicting key, not the later edit of that key.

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
**Grade: A.** `Context.md` shows a long import split into transactions of a few thousand values. A second, read-only
connection was weighed and left out: ordinary sync batches commit in tens of milliseconds, the main context's own
saves run on the main actor anyway, a context query with drafts must use the writer, and a reader trailing the
writer's last commit would bring stale reads right after a save.

**Another connection writing.** An app extension, a second `Database` on the same file, or any other SQLite connection
that holds the write lock makes this database's next write wait, since `Connection.init` sets a busy timeout of five
seconds. A context query with drafts, whose `SAVEPOINT` writes, waits the same way, and a plain read never waits. Only
a lock held longer than five seconds fails a write with `table(code: 5, "database is locked")`, which a context save
survives with its drafts. Tested by `ConnectionTests.aWriteWaitsForAnotherConnectionsLock`.\
**Grade: A.** A wait on the main actor is as long as the other writer's transaction, which an extension keeps short.

**An app extension writing to the same file.** Observers live in one process, and SQLite tells a connection only that
another one committed, through `PRAGMA data_version`. Each context compares it with the value it last saw when it is
made and whenever the app becomes active. When it changed, the database hands every observer, once, a transaction
naming every stored value, so a server sends what the extension left pending, and each context tells every view that
read anything from it to read again, which reaches a view of a value the extension deleted outright. Tested by
`ObserveTests.anotherConnectionsCommitIsHeardAsTheAppBecomesActive`.\
**Grade: A.** A commit an extension makes while the app stays active, such as a widget's intent, is heard the next
time the app becomes active.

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
**Grade: A.** The documentation of `mainContext` and `Context.md` say using it keeps the database for good, so code
that opens and closes databases makes its own contexts.

**A full disk.** A write fails with `SQLITE_FULL`, the transaction rolls back, and the error reaches the caller, a
context's drafts staying. An asset that cannot be copied is kept as given. Untested.\
**Grade: A.**

## Recommendations by priority

Each recommendation names the scenario it comes from. The order within a grade puts first what most apps meet.

### B

**Saving back a value from another zone without `in:` copies it.** Warn in debug builds when an insert without `in:`
makes a new value in `Zone.default` whose id another zone holds. From [Editing through a
context](#editing-through-a-context).

**Localized indexes rebuild after every system update and mix orders after a locale change.** Measure the rebuild, key
the name on the major version, and capture the locale at open. From [Sorting and indexes](#sorting-and-indexes).

**A move between zones takes several calls.** Add `Context.move(_:to:)`. From [Ids and identity](#ids-and-identity).

**A `@Record` default value starts over with the view.** In a debug build, warn when a view's handed id changes while
the value the wrapper inserted under the old id is still a draft no one else holds. From [SwiftUI
wrappers](#swiftui-wrappers).
