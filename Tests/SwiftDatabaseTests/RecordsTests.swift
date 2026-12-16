// `Records` is a SwiftUI property wrapper, so its collection is tested where SwiftUI is, in the macOS job.
#if canImport(SwiftUI)
import Foundation
@testable import SwiftDatabase
import Testing

/// `Records.Collection`, behind `@Records`: the values a context has, loaded a page at a time, changed through the context.
@MainActor
struct RecordsTests {
    typealias Folder = ReferenceTests.Folder

    /// A context holding saved notes titled `titles`, with ids "1", "2", and so on.
    func context(_ titles: [String] = ["a", "b", "c", "d", "e"]) throws -> LocalDatabase.Context {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        try context.database.transaction { batch in
            for (offset, title) in titles.enumerated() { batch.insert(Note(id: "\(offset + 1)", title: title)) }
        }
        return context
    }

    /// The first `batches` batches of the notes `context` has, by title, with each count it is asked to load put in
    /// `loaded`.
    func records(
        in context: (any RecordsContext)?, where predicate: Predicate<Note>? = nil, batchSize: Int? = 2, batches: Int = 1,
        zone: Zone? = nil, loaded: ((Int) -> Void)? = nil
    ) -> Records<Note>.Collection {
        Records.Collection(where: predicate, sortBy: [SortDescriptor(\.title)], batchSize: batchSize, zone: zone, batches: batches, context: context,
                           last: LastRead(), key: "notes", observingValues: false) { loaded?($0) }
    }

    @Test func eachBatchAddsToTheValuesBefore() throws {
        let context = try context()
        let first = records(in: context)
        #expect(first.map(\.title) == ["a", "b"])
        #expect(first.totalCount == 5)
        #expect(records(in: context, batches: 2).map(\.title) == ["a", "b", "c", "d"], "The rows shown keep their places.")
        let all = records(in: context, batches: 3)
        #expect(all.map(\.title) == ["a", "b", "c", "d", "e"])
        #expect(all.totalCount == 5)
        let full = records(in: try self.context(["a", "b"]))
        #expect(full.count == full.totalCount, "Exactly one full batch has nothing more.")
    }

    @Test func withoutABatchSizeEverythingLoads() throws {
        let records = records(in: try context(), batchSize: nil)
        #expect(records.count == 5)
        #expect(records.totalCount == 5)
    }

    @Test func noValuesHasNothingToLoad() throws {
        let records = records(in: try context([]))
        #expect(records.isEmpty)
        #expect(records.totalCount == 0)
    }

    @Test func moreBatchesThanValuesLoadsThemAll() throws {
        let context = try context()
        #expect(records(in: context, batches: 9).count == 5)
        #expect(records(in: context, batches: -3).count == 2, "At least one batch.")
        #expect(records(in: context, batchSize: 0).count == 1, "A batch holds at least one value.")
    }

    @Test func loadMoreAsksForOneMoreBatchUntilEverythingIsLoaded() throws {
        let context = try context()
        var loaded: [Int] = []
        records(in: context, loaded: { loaded.append($0) }).loadMore()
        records(in: context, batches: 2, loaded: { loaded.append($0) }).loadMore()
        records(in: context, batches: 3, loaded: { loaded.append($0) }).loadMore()
        #expect(loaded == [2, 3], "Once everything is loaded, a last row seen again loads nothing.")
    }

    @Test func aValueTheTypeCannotReadNeitherEndsNorStallsLoading() throws {
        let context = try context()
        // "b", in the first batch, is stored with a title Note cannot decode.
        try context.database.execute(#"UPDATE "values" SET value = '{"id":"2","title":7}' WHERE id = '"2"'"#)
        let first = records(in: context)
        #expect(first.map(\.title) == ["a"], "The first batch comes back one short.")
        #expect(first.totalCount == 5, "The count counts every stored value.")
        var loaded: [Int] = []
        records(in: context, loaded: { loaded.append($0) }).loadMore()
        records(in: context, batches: 2, loaded: { loaded.append($0) }).loadMore()
        records(in: context, batches: 3, loaded: { loaded.append($0) }).loadMore()
        #expect(loaded == [2, 3], "Loading goes on past the short batch and stops once every stored value was read.")
        #expect(records(in: context, batches: 3).map(\.title) == ["a", "c", "d", "e"])
    }

    @Test func draftsAreLoadedInOrder() throws {
        let context = try context()
        context.insert(Note(id: "6", title: "aa"))
        try context.delete(Note.self, id: "5")
        #expect(records(in: context).map(\.title) == ["a", "aa"])
        let all = records(in: context, batches: 3)
        #expect(all.map(\.title) == ["a", "aa", "b", "c", "d"])
        #expect(records(in: context).totalCount == 5, "Drafts are counted.")
    }

    @Test func aPredicateNarrowsWhatLoads() throws {
        let records = records(in: try context(), where: #Predicate { $0.title != "b" }, batches: 2)
        #expect(records.map(\.title) == ["a", "c", "d", "e"])
        #expect(records.totalCount == 4)
    }

    @Test func insertAndDeleteAreDrafts() throws {
        let context = try context()
        let records = records(in: context, batchSize: nil)
        records.insert(Note(id: "6", title: "f"))
        try records.delete(Note(id: "1", title: "a"))
        try records.delete(atOffsets: [1, 2])
        #expect(context.hasChanges)
        #expect(self.records(in: context, batchSize: nil).map(\.title) == ["d", "e", "f"])
        #expect(try context.database.fetch(Note.self, id: "1") != nil, "Nothing is saved until the context saves.")
    }

    @Test func aDeleteFollowsTheDeleteRules() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [ReferenceTests.Note.self, ReferenceTests.Tag.self, Folder.self], file: nil))
        try context.insert(ReferenceTests.Note(id: "n1"), into: Folder(id: "f1").notes)
        try context.save()
        let folders = Records<Folder>.Collection(where: nil, sortBy: [], batchSize: nil, zone: nil, batches: 1, context: context,
                                                 last: LastRead(), key: "folders", observingValues: false) { _ in }
        try folders.delete(atOffsets: [0])
        #expect(try context.fetch(ReferenceTests.Note.self, id: "n1") == nil, "Its notes cascade.")
    }

    @Test func aZoneReadsAndWritesThereAndTheDefaultZoneOtherwise() throws {
        let context = try context()
        context.insert(Note(id: "w1", title: "work"), in: "work")
        let work = records(in: context, batchSize: nil, zone: "work")
        #expect(work.map(\.title) == ["work"])
        work.insert(Note(id: "w2", title: "more work"))
        #expect(try context.fetch(Note.self, sortBy: [SortDescriptor(\.title)], in: "work").map(\.title) == ["more work", "work"])
        #expect(try context.fetchCount(Note.self, in: "work") == 2)
        #expect(try context.fetchCount(Note.self) == 5, "The default zone is untouched.")
        #expect(records(in: context, batchSize: nil).count == 5, "No zone is the default zone.")
        #expect(records(in: context, batchSize: nil, zone: Zone.default).count == 5)
    }

    @Test func aCountedPredicateLoadsAndCountsInSQLite() throws {
        let context = try context(["a", "bb", "c", "dd", "e", "ff"])
        let short = #Predicate<Note> { $0.title.count == 1 }
        let first = records(in: context, where: short)
        #expect(first.map(\.title) == ["a", "c"])
        #expect(first.totalCount == 3)
        context.insert(Note(id: "7", title: "b"))
        let drafted = records(in: context, where: short, batches: 2)
        #expect(drafted.map(\.title) == ["a", "b", "c", "e"], "A draft sorts in.")
        #expect(drafted.totalCount == 4)
    }

    @Test func aPredicateSQLiteCannotRunShowsNothing() throws {
        let context = try context()
        let computed = #Predicate<Note> { $0.isShort }
        #expect(throws: DatabaseError.self) { try context.fetchCount(Note.self, where: computed) }
        let records = records(in: context, where: computed)
        #expect(records.isEmpty, "Logged, and shown as no values.")
        #expect(records.totalCount == 0)
    }

    @Test func withoutAContextThereIsNothing() {
        let records = records(in: nil)
        #expect(records.isEmpty)
        #expect(records.totalCount == 0)
        records.insert(Note(id: "1", title: "a"))
    }
}

private extension Note {
    /// Computed, so SQLite cannot read it.
    var isShort: Bool { title.count == 1 }
}
#endif
