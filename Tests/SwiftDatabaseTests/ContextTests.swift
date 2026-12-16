import CSQLite
import Foundation
import Observation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning
#if os(macOS)
import AppKit
#endif

/// Values drafted in a context, read before the database, and saved together.
@MainActor
struct ContextTests {
    typealias Card = EditMergeTests.Card

    func context(for types: [any Codable.Type] = [Note.self]) throws -> LocalDatabase.Context {
        LocalDatabase.Context(try LocalDatabase(for: types, file: nil))
    }

    @Test func aSaveOfManyDeletionsDeletesTheUnsyncedAndKeepsTheSyncedToSend() throws {
        let context = try context()
        try context.database.transaction { batch in
            for id in 1...3 { batch.insert(Note(id: "n\(id)", title: "A")) }
        }
        // n2 reached a server, so its deletion must be sent.
        try context.database.execute(#"UPDATE "values" SET base = NULL WHERE id = '"n2"'"#)
        let heard = Mutex<Set<LocalDatabase.Snapshot.ID>>([])
        let observer = context.database.observe { transaction in heard.withLock { $0.formUnion(transaction.ids) } }
        for id in 1...3 { try context.delete(Note.self, id: "n\(id)") }
        try context.save()
        context.database.waitForObservers()
        #expect(try context.database.text(#"SELECT id, value IS NULL, base IS NOT NULL FROM "values" ORDER BY id"#) == [[#""n2""#, "1", "1"]],
                "The two never synced are gone, and n2 waits as a removal to send.")
        #expect(heard.withLock { $0 }.count == 3)
        _ = observer
    }

    @Test func aQueryIsKeyedByWhatSQLiteRuns() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        func search(_ text: String) -> Predicate<Note> { #Predicate { $0.title.contains(text) } }
        let first: [String]? = context.query(Note.self, where: search("a"), zone: nil)
        #expect(first != nil)
        #expect(context.query(Note.self, where: search("a"), zone: nil) == first, "A predicate made again, as a body run does.")
        #expect(context.query(Note.self, where: search("b"), zone: nil) != first, "Another search.")
        #expect(context.query(Note.self, where: search("a"), zone: "Work") != first, "Another zone.")
        #expect(context.query(Note.self, where: nil, zone: nil) != first)
    }

    @Test func aDraftIsReadBeforeTheDatabase() throws {
        let context = try context()
        context.insert(Note(id: "1", title: "A"))
        #expect(try context.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try context.database.fetch(Note.self, id: "1") == nil, "Nothing is written before save.")
        #expect(context.hasChanges)
        try context.save()
        #expect(!context.hasChanges)
        #expect(try context.database.fetch(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try context.fetch(Note.self, id: "1") == Note(id: "1", title: "A"), "Read from the database once saved.")
    }

    @Test func insertingATypeNotRegisteredStopsTheApp() async {
        await #expect(processExitsWith: .failure) {
            try await MainActor.run {
                LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil)).insert(Code(id: "1"))
            }
        }
    }

    @Test func insertingAValueThatIsNotAJSONObjectStopsTheApp() async {
        await #expect(processExitsWith: .failure) {
            try await MainActor.run {
                LocalDatabase.Context(try LocalDatabase(for: [Note.self, Code.self], file: nil)).insert(Code(id: "1"))
            }
        }
    }

    @Test func insertingAgainReplacesTheDraft() throws {
        let context = try context()
        context.insert(Note(id: "1", title: "A"))
        context.insert(Note(id: "1", title: "B"))
        #expect(try context.fetch(Note.self, id: "1")?.title == "B")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1")?.title == "B")
    }

    @Test func deleteReturnsTheValueAndHidesIt() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "1", title: "A")) }
        #expect(try context.delete(Note.self, id: "1") == Note(id: "1", title: "A"))
        #expect(try context.fetch(Note.self, id: "1") == nil)
        #expect(try context.database.fetch(Note.self, id: "1") != nil, "Nothing is written before save.")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1") == nil)
    }

    @Test func deletingWhatIsNotThereChangesNothing() throws {
        let context = try context()
        #expect(try context.delete(Note.self, id: "1") == nil)
        #expect(!context.hasChanges)
        context.insert(Note(id: "2", title: "New"))
        #expect(try context.delete(Note(id: "2", title: "New")) == Note(id: "2", title: "New"))
        #expect(!context.hasChanges, "A value inserted and deleted before saving was never there.")
    }

    @Test func aValueThisTypeCannotReadCanStillBeDeleted() throws {
        let context = try context()
        try context.database.execute(#"INSERT INTO "values" (zone, owner, type, id, value) VALUES ('Default', '', 'Note', '"1"', ?)"#, [#"{"id":"1","title":5}"#])
        #expect(try context.delete(Note.self, id: "1") == nil, "Unreadable, so nothing to return.")
        #expect(context.hasChanges)
        try context.save()
        #expect(try context.database.text(#"SELECT value FROM "values""#) == [[nil]], "Removed, and kept as a deletion to send.")
    }

    @Test func theMainContextIsMadeOnce() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        #expect(database.mainContext === database.mainContext)
        database.mainContext.insert(Note(id: "1", title: "A"))
        #expect(database.mainContext.hasChanges)
    }

    @Test func everyCallWorksInTheZoneItNames() throws {
        let context = try context()
        context.insert(Note(id: "1", title: "Work"), in: "work")
        #expect(try context.fetch(Note.self, id: "1") == nil, "Not in the default zone.")
        #expect(try context.fetch(Note.self, id: "1", in: "work")?.title == "Work")
        #expect(try context.fetchCount(Note.self, in: "work") == 1)
        #expect(try context.fetchCount(Note.self) == 0)
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1", in: "work")?.title == "Work")
        #expect(try context.database.fetch(Note.self, id: "1") == nil)
    }

    @Test func eachZoneHasItsOwnDrafts() throws {
        let context = try context()
        context.insert(Note(id: "1", title: "Home"))
        context.insert(Note(id: "1", title: "Work"), in: "work")
        #expect(try context.fetch(Note.self, id: "1", in: "work")?.title == "Work")
        #expect(try context.fetch(Note.self, in: "work").map(\.title) == ["Work"])
        #expect(try context.fetch(Note.self, id: "1")?.title == "Home", "Each zone keeps its own drafts.")
        try context.delete(Note.self, id: "1", in: "work")
        #expect(try context.fetch(Note.self, id: "1")?.title == "Home")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1")?.title == "Home")
        #expect(try context.database.fetch(Note.self, id: "1", in: "work") == nil)
    }

    @Test func aSaveIsOneTransactionByTheApp() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "old", title: "Old")) }
        context.database.waitForObservers()
        let transactions = Mutex<[LocalDatabase.Transaction]>([])
        let observer = context.database.observe { transaction in transactions.withLock { $0.append(transaction) } }
        context.insert(Note(id: "1", title: "A"))
        context.insert(Note(id: "2", title: "B"))
        try context.delete(Note.self, id: "old")
        try context.save()
        context.database.waitForObservers()
        let saved = transactions.withLock { $0 }
        #expect(saved.count == 1)
        #expect(saved.first?.author == nil)
        #expect(saved.first?.ids.count == 3)
        withExtendedLifetime(observer) {}
    }

    @Test func nothingChangedWritesNothing() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "1", title: "A")) }
        context.database.waitForObservers()
        context.database.waitForObservers()
        let transactions = Mutex(0)
        let observer = context.database.observe { _ in transactions.withLock { $0 += 1 } }
        try context.save()
        context.insert(Note(id: "1", title: "A"))
        #expect(!context.hasChanges, "A value inserted as it was saved is no change.")
        try context.save()
        context.database.waitForObservers()
        let count: Int = transactions.withLock { $0 }
        #expect(count == 0)
        withExtendedLifetime(observer) {}
    }

    @Test func aFailedSaveKeepsEveryDraft() throws {
        let context = try context()
        try context.database.execute(#"CREATE TEMP TRIGGER refuse BEFORE INSERT ON "values" BEGIN SELECT RAISE(ABORT, 'refused'); END"#)
        context.insert(Note(id: "1", title: "A"))
        context.insert(Note(id: "2", title: "B"))
        #expect(throws: DatabaseError.self) { try context.save() }
        #expect(try context.database.ids().isEmpty, "All or nothing.")
        #expect(context.hasChanges)
        #expect(try context.fetch(Note.self, id: "2")?.title == "B")
        try context.database.execute("DROP TRIGGER refuse")
        try context.save()
        #expect(try context.database.ids().count == 2)
    }

    @Test func rollbackDiscardsEveryDraft() throws {
        let context = try context()
        try context.database.transaction { $0.insert(Note(id: "1", title: "A")) }
        context.insert(Note(id: "1", title: "Edited"))
        context.insert(Note(id: "2", title: "New"))
        context.rollback()
        #expect(!context.hasChanges)
        #expect(try context.fetch(Note.self, id: "1")?.title == "A")
        #expect(try context.fetch(Note.self, id: "2") == nil)
    }

    @Test func aSaveKeepsAChangeSavedSinceTheDraftOpened() throws {
        let context = try context(for: [Card.self])
        try context.database.transaction { $0.insert(Card(id: "c1", title: "A", body: "B")) }
        context.insert(Card(id: "c1", title: "Ours", body: "B"))
        try context.database.transaction { $0.insert(Card(id: "c1", title: "A", body: "Theirs")) }
        try context.save()
        #expect(try context.database.fetch(Card.self, id: "c1") == Card(id: "c1", title: "Ours", body: "Theirs"))
    }

    @Test func aDraftHasItsSavedRelationships() throws {
        let context = LocalDatabase.Context(try ReferenceReadTests().database())
        let note = try #require(try context.fetch(ReferenceReadTests.Note.self, id: "n1"))
        #expect(try context.fetch(note.tags).map(\.id) == [1, 2])
        context.insert(note)
        #expect(try context.fetch(\ReferenceReadTests.Note.tags, of: "n1").map(\.id) == [1, 2], "Read from the draft.")
        #expect(try context.fetch(\ReferenceReadTests.Note.folder, of: "n1")?.id == "f1")
        context.insert(ReferenceReadTests.Note(id: "n3"))
        #expect(try context.fetch(\ReferenceReadTests.Note.tags, of: "n3").isEmpty == true)
    }

    @Test func aDraftIsObserved() throws {
        let context = try context()
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.fetch(Note.self, id: "1")
        } onChange: {
            changed.withLock { $0 = true }
        }
        context.insert(Note(id: "1", title: "A"))
        let didChange: Bool = changed.withLock { $0 }
        #expect(didChange)
    }
}

/// References made and unmade in a context, from either side, under each kind's rules.
@MainActor
struct ContextReferenceTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder
    typealias Album = RelationshipTests.Album
    typealias Photo = RelationshipTests.Photo
    typealias Person = RelationshipTests.Person
    typealias Passport = RelationshipTests.Passport
    typealias Contact = RelationshipTests.Contact

    func context(for types: [any Codable.Type]) throws -> LocalDatabase.Context {
        LocalDatabase.Context(try LocalDatabase(for: types, file: nil))
    }

    /// The value of `type` with `id`, decoded, since a type holding relationships has no memberwise initializer.
    func make<T: Decodable>(_ type: T.Type, _ id: Int) throws(DatabaseError) -> T {
        do { return try JSONDecoder().decode(type, from: Data(#"{"id":\#(id)}"#.utf8)) } catch { throw .schema("\(error)") }
    }

    /// How many references the database holds.
    func savedReferences(in context: LocalDatabase.Context) throws -> Int {
        let count = try context.database.text(#"SELECT count(*) FROM "references" WHERE timestamp IS NOT NULL"#)
        return Int(count.first?.first.flatMap(\.self) ?? "") ?? -1
    }

    @Test func addingFromEitherSideIsOneReference() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.insert(Note(id: "n1"), into: Tag(id: 1).notes)
        try context.save()
        #expect(try savedReferences(in: context) == 1)
        try context.insert(Note(id: "n1"), into: Tag(id: 1).notes)
        #expect(!context.hasChanges, "Added already.")
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [1])
        #expect(try context.fetch(\Tag.notes, of: 1).map(\.id) == ["n1"])
    }

    @Test func aReferenceFetchesItsTargetsFromItsOwnZone() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        // A value made in code is related in the zone this context inserted it in.
        context.insert(Folder(id: "f1"), in: "work")
        try context.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
        try context.insert(Tag(id: 2), into: Note(id: "n1").tags)
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        let note: Note = try #require(try context.fetch(Note.self, id: "n1", in: "work"))
        #expect(try context.fetch(Folder.self, id: "f1") == nil, "Not in the default zone.")
        #expect(try context.fetch(Note.self, id: "n1") == nil)
        #expect(try context.fetch(Note(id: "n1").tags).map(\.id) == [2, 1], "A note made in code is found where this context holds it.")
        #expect(try context.fetch(note.folder)?.id == "f1", "Unsaved, and read from the note's zone.")
        #expect(try context.fetch(note.tags).map(\.id) == [2, 1], "In reference order.")
        try context.save()
        #expect(try context.database.fetch(\Note.folder, of: "n1", in: "work")?.id == "f1")
        #expect(try context.database.fetch(\Note.tags, of: "n1", in: "work").map(\.id) == [2, 1])
        try context.delete(Tag.self, id: 2, in: "work")
        #expect(try context.fetch(note.tags).map(\.id) == [1], "A deleted target is left out.")
    }

    @Test func aNewFolderAndNoteAreReferencedInOneCall() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
        try context.save()
        #expect(try context.database.fetch(\Folder.notes, of: "f1").map(\.id) == ["n1"])
        #expect(try context.database.fetch(\Note.folder, of: "n1")?.id == "f1")
    }

    @Test func aNoteIsInOneFolderFromEitherSide() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Folder(id: "f1"), into: Note(id: "n1").folder)
        try context.save()
        try context.insert(Folder(id: "f2"), into: Note(id: "n1").folder)
        #expect(try context.fetch(\Note.folder, of: "n1")?.id == "f2")
        #expect(try context.fetch(\Folder.notes, of: "f1").isEmpty == true, "Setting the one side replaces the old reference.")
        try context.insert(Note(id: "n1"), into: Folder(id: "f3").notes)
        #expect(try context.fetch(\Note.folder, of: "n1")?.id == "f3", "So does adding the note to another folder.")
        #expect(try context.fetch(\Folder.notes, of: "f2").isEmpty == true)
        try context.save()
        #expect(try savedReferences(in: context) == 1)
        #expect(try context.database.fetch(\Folder.notes, of: "f3").map(\.id) == ["n1"])
    }

    @Test func manyToManyAppendsAndKeepsItsOrder() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        for id in [2, 1, 3] { try context.insert(Tag(id: id), into: Note(id: "n1").tags) }
        try context.save()
        try context.insert(Tag(id: 2), into: Note(id: "n1").tags)
        try context.insert(Tag(id: 4), into: Note(id: "n1").tags)
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [2, 1, 3, 4], "A repeat keeps its place.")
        try context.insert(Note(id: "n2"), into: Tag(id: 2).notes)
        #expect(try context.fetch(\Tag.notes, of: 2).map(\.id) == ["n1", "n2"])
    }

    @Test func removeDeletesOnlyTheReference() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.insert(Folder(id: "f1"), into: Note(id: "n1").folder)
        try context.save()
        try context.remove(Tag(id: 1), from: Note(id: "n1").tags)
        try context.remove(Note(id: "n1"), from: Folder(id: "f1").notes)
        #expect(try context.fetch(\Note.tags, of: "n1").isEmpty == true)
        #expect(try context.fetch(\Note.folder, of: "n1") == nil, "Removed from the other side.")
        try context.save()
        #expect(try savedReferences(in: context) == 0)
        #expect(try context.database.fetch(Tag.self, id: 1) != nil, "Both values stay.")
        #expect(try context.database.fetch(Folder.self, id: "f1") != nil)
    }

    @Test func fetchShowsUnsavedReferencesUntilRollback() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.save()
        try context.remove(Tag(id: 1), from: Note(id: "n1").tags)
        try context.insert(Tag(id: 2), into: Note(id: "n1").tags)
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [2])
        #expect(try context.fetch(\Tag.notes, of: 2).map(\.id) == ["n1"])
        #expect(try context.database.fetch(\Note.tags, of: "n1").map(\.id) == [1], "Nothing is written before save.")
        context.rollback()
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [1])
        #expect(try context.fetch(Tag.self, id: 2) == nil, "The tag inserted by adding goes too.")
    }

    @Test func aOneToOneHoldsOneOnEachSide() throws {
        let context = try context(for: [Person.self, Passport.self])
        let first = try make(Person.self, 1), second = try make(Person.self, 2), passport = try make(Passport.self, 9)
        try context.insert(passport, into: first.passport)
        try context.insert(second, into: passport.owner)
        #expect(try context.fetch(\Person.passport, of: 1) == nil)
        #expect(try context.fetch(\Person.passport, of: 2)?.id == 9)
        #expect(try context.fetch(\Passport.owner, of: 9)?.id == 2)
    }

    @Test func aOneSidedReferenceHoldsOneAndItsTargetKnowsNothing() throws {
        let context = try context(for: [Album.self, Photo.self])
        let album = try make(Album.self, 1)
        try context.insert(Photo(id: 1), into: album.cover)
        try context.insert(Photo(id: 2), into: album.cover)
        try context.insert(Photo(id: 1), into: album.photos)
        try context.save()
        #expect(try context.fetch(\Album.cover, of: 1)?.id == 2)
        #expect(try context.fetch(\Album.photos, of: 1).map(\.id) == [1])
        #expect(try savedReferences(in: context) == 2)
    }

    @Test func aPropertyThatIsItsOwnOtherSideReferencesBothValues() throws {
        let context = try context(for: [Contact.self])
        let first = try make(Contact.self, 1), second = try make(Contact.self, 2)
        try context.insert(second, into: first.friends)
        #expect(try context.fetch(\Contact.friends, of: 2).map(\.id) == [1])
        try context.save()
        try context.insert(first, into: second.friends)
        #expect(!context.hasChanges, "The same reference from the other end.")
        #expect(try context.fetch(\Contact.colleagues, of: 1).isEmpty == true)
        #expect(throws: DatabaseError.self) { try context.insert(first, into: first.friends) }
    }

    @Test func aKeyPathThatIsNotARelationshipThrows() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        #expect(throws: DatabaseError.self) { try context.insert(Tag(id: 1), into: Note(id: "n1").noTags) }
        #expect(!context.hasChanges)
    }
}

private extension ReferenceTests.Note {
    /// A computed list of references, which no reference can fill.
    var noTags: [ReferenceTests.Tag] { [] }
}

/// Deleting in a context: references go with their value, `.cascade` follows, and `.deleteOrphans` deletes only what
/// nothing else holds.
@MainActor
struct ContextDeleteRuleTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder
    typealias Album = RelationshipTests.Album
    typealias Photo = RelationshipTests.Photo
    typealias Person = RelationshipTests.Person
    typealias Passport = RelationshipTests.Passport
    typealias Contact = RelationshipTests.Contact
    typealias Playlist = RelationshipTests.Playlist
    typealias Song = RelationshipTests.Song
    typealias Label = RelationshipTests.Label
    typealias Memo = RelationshipTests.Memo

    struct Shelf: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .cascade) var books: [Book]
    }

    struct Book: Codable, Identifiable {
        var id: Int
        @Reference(from: \Shelf.books) var shelf: Shelf?
        @References(deleteRule: .deleteOrphans) var pages: [Page]
    }

    struct Page: Codable, Identifiable {
        var id: Int
        @Reference var next: Page?
        init(id: Int) { self.id = id }
    }

    // A membership belongs to its account and its team, so deleting either deletes it.
    struct Account: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .cascade) var memberships: [Membership]
    }

    struct Team: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .cascade) var memberships: [Membership]
    }

    struct Membership: Codable, Identifiable {
        var id: Int
        @Reference(from: \Account.memberships) var account: Account?
        @Reference(from: \Team.memberships) var team: Team?
    }

    let references = ContextReferenceTests()

    func context(for types: [any Codable.Type]) throws -> LocalDatabase.Context {
        try references.context(for: types)
    }

    func make<T: Decodable>(_ type: T.Type, _ id: Int) throws(DatabaseError) -> T {
        try references.make(type, id)
    }

    @Test func deletingANoteDeletesItsReferencesAndKeepsItsTags() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.insert(Folder(id: "f1"), into: Note(id: "n1").folder)
        try context.insert(Note(id: "n2"), into: Note(id: "n1").related)
        try context.save()
        #expect(try context.delete(Note.self, id: "n1")?.id == "n1", "Returned as it was.")
        #expect(try context.fetch(\Tag.notes, of: 1).isEmpty == true)
        #expect(try context.fetch(\Folder.notes, of: "f1").isEmpty == true)
        try context.save()
        #expect(try references.savedReferences(in: context) == 0)
        #expect(try context.database.fetch(Tag.self, id: 1) != nil)
        #expect(try context.database.fetch(Note.self, id: "n2") != nil, "A one-sided reference's target stays.")
    }

    @Test func deletingAFolderCascadesToItsNotesAndTheirReferences() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
        try context.insert(Note(id: "n2"), into: Folder(id: "f1").notes)
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.insert(Note(id: "n3"), into: Folder(id: "f2").notes)
        try context.save()
        try context.delete(Folder(id: "f1"))
        #expect(try context.fetch(Note.self, id: "n1") == nil)
        #expect(try context.fetch(Note.self, id: "n2") == nil)
        #expect(try context.fetch(\Tag.notes, of: 1).isEmpty == true, "The tag stays, without its note.")
        try context.save()
        #expect(try references.savedReferences(in: context) == 1, "Only the other folder's reference is left.")
        #expect(try context.database.fetch(\Note.folder, of: "n3")?.id == "f2")
    }

    @Test func aOneToOneCascadeDeletesTheOtherSide() throws {
        let context = try context(for: [Person.self, Passport.self])
        try context.insert(try make(Passport.self, 9), into: try make(Person.self, 1).passport)
        try context.delete(Person.self, id: 1)
        #expect(try context.fetch(Passport.self, id: 9) == nil)
        try context.save()
        #expect(try context.database.ids().isEmpty, "Never saved, so nothing is left to send.")
    }

    @Test func aChildOfTwoCascadingParentsGoesWithEither() throws {
        let context = try context(for: [Account.self, Team.self, Membership.self])
        try context.insert(try make(Membership.self, 1), into: try make(Account.self, 1).memberships)
        try context.insert(try make(Membership.self, 1), into: try make(Team.self, 1).memberships)
        try context.insert(try make(Membership.self, 2), into: try make(Account.self, 1).memberships)
        try context.insert(try make(Membership.self, 2), into: try make(Team.self, 2).memberships)
        try context.save()
        try context.delete(Team.self, id: 1)
        #expect(try context.fetch(Membership.self, id: 1) == nil)
        #expect(try context.fetch(\Account.memberships, of: 1).map(\.id) == [2])
        try context.delete(Account.self, id: 1)
        #expect(try context.fetch(Membership.self, id: 2) == nil)
        #expect(try context.fetch(\Team.memberships, of: 2).isEmpty == true, "The other parent stays.")
    }

    @Test func deleteOrphansDeletesOnlyWhatNothingElseHolds() throws {
        let context = try context(for: [Playlist.self, Song.self])
        try context.insert(Song(id: 1), into: try make(Playlist.self, 1).songs)
        try context.insert(Song(id: 2), into: try make(Playlist.self, 1).songs)
        try context.insert(Song(id: 2), into: try make(Playlist.self, 2).songs)
        try context.save()
        try context.delete(Playlist.self, id: 1)
        #expect(try context.fetch(Song.self, id: 1) == nil)
        #expect(try context.fetch(Song.self, id: 2) != nil, "Another playlist's one-sided reference still holds it.")
        try context.delete(Playlist.self, id: 2)
        #expect(try context.fetch(Song.self, id: 2) == nil, "Gone with the last playlist holding it.")
        try context.save()
        #expect(try context.database.ids().isEmpty)
    }

    @Test func aRelationshipKeepsASharedTarget() throws {
        let context = try context(for: [Label.self, Memo.self])
        try context.insert(try make(Memo.self, 1), into: try make(Label.self, 1).memos)
        try context.insert(try make(Memo.self, 2), into: try make(Label.self, 1).memos)
        try context.insert(try make(Memo.self, 1), into: try make(Label.self, 2).memos)
        try context.save()
        try context.delete(Label.self, id: 1)
        #expect(try context.fetch(\Memo.labels, of: 1).map(\.id) == [2])
        #expect(try context.fetch(Memo.self, id: 2) == nil)
    }

    @Test func deleteOrphansFollowsACascadeAndWhatOnlyTheDeletedHeld() throws {
        let context = try context(for: [Shelf.self, Book.self, Page.self])
        try context.insert(try make(Book.self, 1), into: try make(Shelf.self, 1).books)
        try context.insert(Page(id: 1), into: try make(Book.self, 1).pages)
        try context.insert(Page(id: 2), into: try make(Book.self, 1).pages)
        try context.insert(Page(id: 2), into: Page(id: 1).next)
        try context.save()
        try context.delete(Shelf.self, id: 1)
        #expect(try context.fetch(Book.self, id: 1) == nil)
        #expect(try context.fetch(Page.self, id: 1) == nil, "Its own one-sided reference never keeps it.")
        #expect(try context.fetch(Page.self, id: 2) == nil, "Held only by a page that went too.")
        try context.save()
        #expect(try context.database.ids().isEmpty)
    }

    @Test func aOneSidedReferenceKeepsItsTarget() throws {
        let context = try context(for: [Shelf.self, Book.self, Page.self])
        try context.insert(Page(id: 3), into: try make(Book.self, 1).pages)
        try context.insert(Page(id: 3), into: Page(id: 4).next)
        try context.save()
        try context.delete(Book.self, id: 1)
        #expect(try context.fetch(Page.self, id: 3) != nil)
        #expect(try context.fetch(\Page.next, of: 4)?.id == 3)
    }

    @Test func aBatchDeletesWhatAContextDeletes() throws {
        let types: [any Codable.Type] = [Note.self, Tag.self, Folder.self]
        func made() throws -> LocalDatabase {
            let database = try LocalDatabase(for: types, file: nil)
            try database.transaction { batch in
                try batch.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
                try batch.insert(Note(id: "n2"), into: Folder(id: "f1").notes)
                try batch.insert(Tag(id: 1), into: Note(id: "n1").tags)
                try batch.insert(Note(id: "n3"), into: Note(id: "n1").related)
                try batch.insert(Note(id: "n4"), into: Folder(id: "f2").notes)
            }
            return database
        }
        let byContext = LocalDatabase.Context(try made())
        try byContext.delete(Folder.self, id: "f1")
        try byContext.save()
        let byBatch = try made()
        try byBatch.transaction { $0.delete(Folder.self, id: "f1") }
        #expect(try byBatch.ids() == byContext.database.ids())
        #expect(try byBatch.ids().count == 5, "The other folder, its note and reference, the tag and the one-sided target.")
    }

    @Test func aDeletedFriendLeavesEveryList() throws {
        let context = try context(for: [Contact.self])
        let first = try make(Contact.self, 1)
        for id in [2, 3] { try context.insert(try make(Contact.self, id), into: first.friends) }
        try context.insert(try make(Contact.self, 3), into: try make(Contact.self, 2).friends)
        try context.save()
        try context.delete(Contact.self, id: 2)
        #expect(try context.fetch(\Contact.friends, of: 1).map(\.id) == [3])
        #expect(try context.fetch(\Contact.friends, of: 3).map(\.id) == [1])
    }

    @Test func aDeletedOneSidedTargetLeavesItsHolder() throws {
        let context = try context(for: [Album.self, Photo.self])
        try context.insert(Photo(id: 1), into: try make(Album.self, 1).cover)
        try context.save()
        try context.delete(Photo.self, id: 1)
        #expect(try context.fetch(\Album.cover, of: 1) == nil)
        try context.save()
        #expect(try references.savedReferences(in: context) == 0)
    }

    @Test func deletingWhatAPredicateAcceptsFollowsEachValuesRules() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
        try context.insert(Note(id: "n2"), into: Folder(id: "f2").notes)
        try context.insert(Note(id: "n3"), into: Folder(id: "f3").notes)
        try context.save()
        context.insert(Folder(id: "f4"))
        let deleted: [Folder] = try context.delete(Folder.self, where: #Predicate { $0.id != "f2" })
        #expect(deleted.map(\.id) == ["f1", "f3", "f4"], "A value drafted here is deleted too.")
        #expect(try context.fetch(Folder.self).map(\.id) == ["f2"])
        #expect(try context.fetch(Note.self).map(\.id) == ["n2"], "Each folder's notes cascade.")
        #expect(try context.database.fetchCount(Folder.self) == 3, "Nothing is written before save.")
        try context.save()
        #expect(try context.database.fetch(Folder.self).map(\.id) == ["f2"])
        #expect(try references.savedReferences(in: context) == 1)
    }

    /// A tree of branches, each deleting its children.
    struct Branch: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .cascade) var children: [Branch]
        @Reference(from: \Branch.children) var parent: Branch?
        init(id: Int) { self.id = id }
    }

    @Test func aDeepCascadeAndAPredicateDeleteEveryLevelOnceAndUndoTogether() throws {
        let context = try context(for: [Branch.self])
        // Four children each: 1 at the root, 4, 16, then 64 leaves, 85 in all.
        try context.database.transaction { batch in
            for id in 0..<85 { batch.insert(Branch(id: id)) }
            for id in 1..<85 { batch.insert(id: id, into: (id - 1) / 4, at: \Branch.children) }
        }
        try context.delete(Branch.self, id: 1)
        // Branch 1 holds 5...8, which hold 21...36.
        #expect(try context.fetchCount(Branch.self) == 85 - 21, "Branch 1, its 4 children and their 16.")
        #expect(try context.fetch(Branch(id: 0).children).map(\.id) == [2, 3, 4])
        let deleted: [Branch] = try context.delete(Branch.self, where: #Predicate { $0.id == 2 || $0.id == 3 })
        #expect(deleted.map(\.id) == [2, 3])
        #expect(try context.fetchCount(Branch.self) == 85 - 63, "Each subtree once, though they share a parent.")
        context.rollback()
        #expect(try context.fetchCount(Branch.self) == 85)
    }

    @Test func deletingATypeWithoutAPredicateDeletesEveryOne() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.insert(Tag(id: 2), into: Note(id: "n1").tags)
        try context.save()
        #expect(try context.delete(Tag.self).map(\.id) == [1, 2])
        #expect(try context.fetchCount(Tag.self) == 0)
        #expect(try context.fetch(\Note.tags, of: "n1").isEmpty == true, "Their references go with them.")
        context.rollback()
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [1, 2])
    }

    @Test func deletingAZoneEmptiesItUntilRollbackOrSave() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        context.insert(Note(id: "n1"), in: "work")
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.save()
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.save()
        context.insert(Note(id: "n2"), in: "work")
        try context.insert(Folder(id: "f1"), into: Note(id: "n2").folder)
        context.insert(Folder(id: "f9"))

        try context.delete(zone: "work")
        #expect(try context.fetch(Note.self, in: "work").isEmpty)
        #expect(try context.fetch(Tag.self, in: "work").isEmpty)
        #expect(try context.fetch(Folder.self, in: "work").isEmpty, "A value inserted there and never saved goes too.")
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [1], "Another zone keeps its values and references.")
        #expect(try context.fetch(Folder.self).map(\.id) == ["f9"], "And its drafts.")

        context.rollback()
        #expect(try context.fetch(Tag.self, in: "work").map(\.id) == [1], "What was saved there is back.")
        #expect(try context.fetch(Folder.self, in: "work").isEmpty, "A draft rollback drops stays dropped.")

        try context.delete(zone: "work")
        try context.save()
        #expect(try context.database.fetch(Note.self, in: "work").isEmpty)
        #expect(try context.database.fetch(Tag.self, in: "work").isEmpty)
        #expect(try context.database.text(#"SELECT count(*) FROM "values" WHERE zone = 'work' AND value IS NOT NULL"#) == [["0"]])
        #expect(try references.savedReferences(in: context) == 1, "The default zone's reference stays.")
        #expect(!context.hasChanges)
    }

    @Test func deletingAnEmptyZoneChangesNothing() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.delete(zone: "nowhere")
        #expect(!context.hasChanges)
    }

    @Test func rollbackRestoresWhatADeleteReached() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        try context.insert(Note(id: "n1"), into: Folder(id: "f1").notes)
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.save()
        try context.delete(Folder.self, id: "f1")
        context.rollback()
        #expect(try context.fetch(\Note.folder, of: "n1")?.id == "f1")
        #expect(try context.fetch(\Note.tags, of: "n1").map(\.id) == [1])
    }
}

/// A context following what others save: drafts rebased, references left by deletions cleaned up, reads refreshed.
@MainActor
struct ContextFollowTests {
    typealias Card = EditMergeTests.Card
    typealias Folder = ReferenceTests.Folder
    typealias Tag = ReferenceTests.Tag

    /// Runs `change`, which saves to the database, and returns once `context` followed it far enough to tell a view
    /// that read what `read` reads, or when it gives up, whether it told it.
    @discardableResult
    func followed(_ context: LocalDatabase.Context, reading read: () -> Void, change: () throws -> Void) async rethrows -> Bool {
        let changed = Mutex(false)
        withObservationTracking(read) {
            changed.withLock { $0 = true }
        }
        try change()
        context.database.waitForObservers()
        for _ in 0..<10_000 where !changed.withLock({ $0 }) {
            await Task.yield()
        }
        return changed.withLock { $0 }
    }

    @Test func refreshReturnsOnceTheContextFollowedEveryCommit() async throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        try context.database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: nil)])
        context.insert(Note(id: "1", title: "A"))
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.fetch(Note.self, id: "1")
        } onChange: {
            changed.withLock { $0 = true }
        }
        try context.database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: nil)])
        try await context.refresh()
        let didChange: Bool = changed.withLock { $0 }
        #expect(didChange, "Followed before returning.")
        #expect(try context.fetch(Note.self, id: "1")?.title == "B", "The untouched draft took the saved value.")
        #expect(context.hasChanges == false)
    }

    @Test func fetchingByIDReadsTheDraftOrSavedValue() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        let note = Note(id: "1", title: "A")
        #expect(try context.fetch(Note.self, id: note.id) == nil, "Never saved.")
        context.insert(Note(id: "1", title: "B"))
        #expect(try context.fetch(Note.self, id: note.id)?.title == "B")
        try context.save()
        try context.delete(note)
        #expect(try context.fetch(Note.self, id: note.id) == nil)
        context.rollback()
        #expect(try context.fetch(Note.self, id: note.id)?.title == "B")
    }

    @Test func anUntouchedDraftTakesTheSavedValue() async throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        try context.database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: nil)])
        context.insert(Note(id: "1", title: "A"))
        try await followed(context, reading: { _ = try? context.fetch(Note.self, id: "1") }) {
            try context.database.save(server: [server(#"{"id":"1","title":"B"}"#, tag: nil)])
        }
        #expect(try context.fetch(Note.self, id: "1")?.title == "B")
        #expect(!context.hasChanges)
    }

    @Test func aSaveBetweenAnEditAndItsSaveIsMerged() async throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Card.self], file: nil))
        try context.database.save(server: [server(#"{"id":"c1","title":"A","body":"B"}"#, type: "Card", tag: nil)])
        context.insert(Card(id: "c1", title: "Ours", body: "B"))
        try await followed(context, reading: { _ = try? context.fetch(Card.self, id: "c1") }) {
            try context.database.save(server: [server(#"{"id":"c1","title":"A","body":"Theirs"}"#, type: "Card", tag: nil)])
        }
        #expect(try context.fetch(Card.self, id: "c1") == Card(id: "c1", title: "Ours", body: "Theirs"), "Rebased while editing.")
        #expect(context.hasChanges)
        try context.save()
        #expect(try context.database.fetch(Card.self, id: "c1") == Card(id: "c1", title: "Ours", body: "Theirs"))
    }

    @Test func anEditOfAValueDeletedElsewhereIsKept() async throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        try context.database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: nil)])
        context.insert(Note(id: "1", title: "Edited"))
        try await followed(context, reading: { _ = try? context.fetch(Note.self, id: "1") }) {
            try context.database.save(server: [removal("1")])
        }
        #expect(try context.fetch(Note.self, id: "1")?.title == "Edited")
        try context.save()
        #expect(try context.database.fetch(Note.self, id: "1")?.title == "Edited", "Saved again as new.")
    }

    @Test func aValueDeletedElsewhereLeavesNoReferences() async throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [ReferenceTests.Note.self, Tag.self, Folder.self], file: nil))
        try context.database.save(server: [server(#"{"id":"n1"}"#, tag: nil)])
        try context.insert(Tag(id: 1), into: ReferenceTests.Note(id: "n1").tags)
        try context.save()
        try await followed(context, reading: { _ = try? context.fetch(ReferenceTests.Note.self, id: "n1") }) {
            try context.database.save(server: [removal("n1")])
        }
        context.database.waitForObservers()
        #expect(try ContextReferenceTests().savedReferences(in: context) == 0)
        #expect(try context.fetch(\Tag.notes, of: 1).isEmpty == true)
        #expect(try context.database.fetch(Tag.self, id: 1) != nil, "A sync never cascades.")
    }

    @Test func aReadIsRefreshedWhenTheDatabaseChanges() async throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        let didChange: Bool = try await followed(context, reading: { _ = try? context.fetch(Note.self, id: "1") }) {
            try context.database.save(server: [server(#"{"id":"1","title":"A"}"#, tag: nil)])
        }
        #expect(didChange)
        #expect(try context.fetch(Note.self, id: "1")?.title == "A")
    }

    @Test func aReleasedContextStopsFollowing() async throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        weak var released: LocalDatabase.Context?
        do {
            let context = LocalDatabase.Context(database)
            released = context
            context.insert(Note(id: "1", title: "A"))
            try context.save()
        }
        for _ in 0..<100 { await Task.yield() }
        #expect(released == nil)
        #expect(database.observers.withLock { $0.handlers.isEmpty })
        try database.transaction { $0.insert(Note(id: "2", title: "B")) }
        database.waitForObservers()
    }
}

/// What a draft tells the views that read the context: a value's reader hears only that value, a list hears values
/// coming and going and edits to the properties it filters and sorts on, and a property's references are heard apart
/// from every other value's.
@MainActor
struct ContextObservationTests {
    typealias Card = EditMergeTests.Card
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    /// Whether `change` tells a view that read what `read` reads.
    func tells(reading read: () -> Void, _ change: () throws -> Void) rethrows -> Bool {
        let changed = Mutex(false)
        withObservationTracking(read) {
            changed.withLock { $0 = true }
        }
        try change()
        return changed.withLock { $0 }
    }

    /// A context over two saved cards: `c1` titled A, `c2` titled B.
    func cards() throws -> LocalDatabase.Context {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Card.self], file: nil))
        try context.database.transaction { batch in
            batch.insert(Card(id: "c1", title: "A", body: "x"))
            batch.insert(Card(id: "c2", title: "B", body: "y"))
        }
        return context
    }

    @Test func aValuesReaderHearsOnlyThatValue() throws {
        let context = try cards()
        let card: () -> Void = { _ = try? context.fetch(Card.self, id: "c1") }
        #expect(!tells(reading: card) { context.insert(Card(id: "c2", title: "B", body: "edited")) }, "Another value.")
        #expect(!tells(reading: card) { context.insert(Card(id: "c3", title: "C", body: "z")) }, "A new value.")
        #expect(!tells(reading: card) { context.insert(Card(id: "c1", title: "A", body: "x")) }, "Inserted as it is.")
        #expect(tells(reading: card) { context.insert(Card(id: "c1", title: "A", body: "edited")) })
        #expect(tells(reading: card) { _ = try? context.delete(Card.self, id: "c1") })
        #expect(tells(reading: card) { context.rollback() })
    }

    @Test func aListHearsValuesComingAndGoing() throws {
        let context = try cards()
        let list: () -> Void = { _ = try? context.fetch(Card.self, where: #Predicate { $0.title == "A" }) }
        #expect(tells(reading: list) { context.insert(Card(id: "c3", title: "C", body: "z")) }, "Any new value, which it may hold.")
        #expect(tells(reading: list) { _ = try? context.delete(Card.self, id: "c2") }, "Any value gone, which it may have held.")
    }

    @Test func aListHearsEditsToThePropertiesItFiltersOn() throws {
        let context = try cards()
        let list: () -> Void = { _ = try? context.fetch(Card.self, where: #Predicate { $0.title == "A" }) }
        #expect(!tells(reading: list) { context.insert(Card(id: "c2", title: "B", body: "edited")) }, "Neither its value nor its filter.")
        #expect(tells(reading: list) { context.insert(Card(id: "c2", title: "A", body: "edited")) }, "Now one of its values.")
        #expect(tells(reading: list) { context.insert(Card(id: "c1", title: "A", body: "edited")) }, "One of its values.")
    }

    @Test func aListHearsEditsToThePropertiesItSortsOn() throws {
        let context = try cards()
        let sorted: () -> Void = { _ = try? context.fetch(Card.self, where: #Predicate { $0.title == "A" }, sortBy: [SortDescriptor(\.body)]) }
        #expect(tells(reading: sorted) { context.insert(Card(id: "c2", title: "B", body: "edited")) })
        let computed: () -> Void = { _ = try? context.fetch(Card.self, where: #Predicate { $0.title == "A" }, sortBy: [SortDescriptor(\.bodyLength)]) }
        #expect(tells(reading: computed) { context.insert(Card(id: "c2", title: "B", body: "again")) }, "A property it cannot name: every edit.")
    }

    @Test func aCountHearsWhatItsListWould() throws {
        let context = try cards()
        let count: () -> Void = { _ = try? context.fetchCount(Card.self, where: #Predicate { $0.title == "A" }) }
        #expect(!tells(reading: count) { context.insert(Card(id: "c2", title: "B", body: "edited")) })
        #expect(tells(reading: count) { context.insert(Card(id: "c2", title: "A", body: "edited")) })
    }

    @Test func hasChangesHearsEachDraftAndSave() throws {
        let context = try cards()
        let unsaved: () -> Void = { _ = context.hasChanges }
        #expect(tells(reading: unsaved) { context.insert(Card(id: "c1", title: "A", body: "edited")) })
        #expect(tells(reading: unsaved) { try? context.save() })
    }

    @Test func aViewsLastReadIsPatchedWhereOnlyValuesChanged() throws {
        let context = try cards()
        let last = LastRead<Card>()
        var fetches: Int = 0
        func read() throws -> [String] {
            try last.read(from: context, for: "cards", zone: nil, observingValues: true) { context throws(DatabaseError) in
                fetches += 1
                return try context.fetch(Card.self, where: nil, sortBy: [SortDescriptor(\.id)], limit: nil, zone: nil)
            }.values.map(\.body)
        }
        #expect(try read() == ["x", "y"])
        context.insert(Card(id: "c2", title: "B", body: "edited"))
        #expect(try read() == ["x", "edited"])
        #expect(fetches == 1, "Only the edited value was read again.")
        context.insert(Card(id: "c3", title: "C", body: "z"))
        #expect(try read() == ["x", "edited", "z"])
        #expect(fetches == 2, "A new value reads the list again.")
    }

    @Test func aPropertysReferencesAreHeardApart() throws {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil))
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.insert(Tag(id: 2), into: Note(id: "n2").tags)
        try context.save()
        let n1: Note = try #require(try context.fetch(Note.self, id: "n1"))
        let tags: () -> Void = { _ = try? context.fetch(n1.tags) as [Tag] }
        #expect(!tells(reading: tags) { try? context.insert(Tag(id: 3), into: Note(id: "n2").tags) }, "Another note's tags.")
        #expect(!tells(reading: tags) { try? context.insert(Note(id: "n1"), into: Folder(id: "f1").notes) }, "Its folder.")
        #expect(tells(reading: tags) { try? context.insert(Tag(id: 4), into: Note(id: "n1").tags) })
        #expect(tells(reading: tags) { try? context.remove(Tag(id: 1), from: Note(id: "n1").tags) })
        let folders: () -> Void = { _ = try? context.fetch(Folder.self) }
        #expect(!tells(reading: folders) { try? context.insert(Tag(id: 5), into: Note(id: "n2").tags) }, "Nothing a folder holds.")
    }

    @Test func referencesReadAgainOnlyOnceSomethingChanged() throws {
        let database = try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil)
        let context = LocalDatabase.Context(database), other = LocalDatabase.Context(database)
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.save()
        let note: Note = try #require(try context.fetch(Note.self, id: "n1"))
        #expect(try context.fetch(note.tags).map(\.id) == [1], "Nothing changed since it was read.")
        try database.transaction { batch in
            batch.insert(Tag(id: 2))
            batch.insert(id: 2, into: "n1", at: \Note.tags)
        }
        #expect(try context.fetch(note.tags).map(\.id) == [1, 2], "Saved elsewhere since.")
        let again: Note = try #require(try context.fetch(Note.self, id: "n1"))
        try context.insert(Tag(id: 3), into: again.tags)
        #expect(try context.fetch(again.tags).map(\.id) == [1, 2, 3], "Drafted here since.")
        #expect(try other.fetch(again.tags).map(\.id) == [1, 2], "Read by another context, which has no such draft.")
    }
}

extension EditMergeTests.Card {
    /// Computed, so no query can name it.
    var bodyLength: Int { body.count }
}

/// Queries in a context: the database's answer with the drafts laid over it, exactly as if they were saved.
@MainActor
struct ContextQueryTests {
    func context() throws -> LocalDatabase.Context {
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil))
        try context.database.transaction { batch in
            for (id, title) in zip(1...9, ["e", "b", "h", "a", "i", "c", "g", "d", "f"]) { batch.insert(Note(id: "\(id)", title: title)) }
        }
        return context
    }

    @Test func draftsShowInQueries() throws {
        let context = try context()
        context.insert(Note(id: "10", title: "bb"))
        context.insert(Note(id: "4", title: "z"))
        try context.delete(Note.self, id: "2")
        let sort = [SortDescriptor(\Note.title, comparator: .lexical)]
        #expect(try context.fetch(Note.self, sortBy: sort).map(\.title) == ["bb", "c", "d", "e", "f", "g", "h", "i", "z"])
        #expect(try context.fetch(Note.self, where: #Predicate { $0.title < "d" }, sortBy: sort).map(\.title) == ["bb", "c"])
        #expect(try context.fetchCount(Note.self) == 9)
        #expect(try context.fetchCount(Note.self, where: #Predicate { $0.title > "g" }) == 3)
        #expect(try context.database.fetchCount(Note.self) == 9, "The database itself is unchanged.")
    }

    @Test func pagingMatchesSwiftOverTheDraftedValues() throws {
        let context = try context()
        context.insert(Note(id: "10", title: "a"))
        context.insert(Note(id: "5", title: "a"))
        try context.delete(Note.self, id: "8")
        let all: [Note] = try (1...10).compactMap { try context.fetch(Note.self, id: "\($0)") }
            .sorted { LocalDatabase.Snapshot.ID(Note.self, id: $0.id).text < LocalDatabase.Snapshot.ID(Note.self, id: $1.id).text }
        for sort in [[], [SortDescriptor(\Note.title)], [SortDescriptor(\Note.title, order: .reverse)]] {
            for offset in 0..<6 {
                let expected: [String] = Array(all.sorted(using: sort).dropFirst(offset).prefix(3)).map(\.id)
                #expect(try context.fetch(Note.self, sortBy: sort, offset: offset, limit: 3).map(\.id) == expected, "\(sort.map(\.order)) from \(offset)")
            }
        }
    }

    @Test func aQueryOverDraftsLeavesNothingBehind() throws {
        let context = try context()
        context.database.waitForObservers()
        let transactions = Mutex(0)
        let observer = context.database.observe { _ in transactions.withLock { $0 += 1 } }
        defer { withExtendedLifetime(observer) {} }
        context.insert(Note(id: "20", title: "new"))
        try context.delete(Note.self, id: "3")
        let changes: Int = context.database.changes
        #expect(try context.fetch(Note.self, sortBy: [SortDescriptor(\Note.title)], limit: 2).map(\.title) == ["a", "b"])
        #expect(try context.fetchCount(Note.self) == 9)
        #expect(context.database.changes == changes, "Drafts written in for a query are not counted as writes.")
        #expect(try context.database.text(#"SELECT count(*) FROM "values" WHERE value IS NOT NULL"#) == [["9"]], "Every draft was taken out again.")
        #expect(try context.database.fetch(Note.self, id: "20") == nil && context.database.fetch(Note.self, id: "3") != nil)
        context.database.waitForObservers()
        #expect(transactions.withLock { $0 } == 0, "No observer hears of a query.")
        try context.save()
        #expect(try context.database.fetchCount(Note.self) == 9)
    }

    @Test func aDraftedReferenceChangesARelationshipQuery() throws {
        typealias Note = ReferenceTests.Note
        typealias Tag = ReferenceTests.Tag
        let context = LocalDatabase.Context(try LocalDatabase(for: [Note.self, Tag.self, ReferenceTests.Folder.self], file: nil))
        try context.insert(Tag(id: 1), into: Note(id: "n1").tags)
        try context.save()
        let one = 1, two = 2
        try context.insert(Tag(id: 2), into: Note(id: "n2").tags)
        try context.remove(Tag(id: 1), from: Note(id: "n1").tags)
        #expect(try context.fetch(Note.self, where: #Predicate { $0.tags.contains { $0.id == two } }).map(\.id) == ["n2"])
        #expect(try context.fetch(Note.self, where: #Predicate { $0.tags.contains { $0.id == one } }).isEmpty)
        #expect(try context.database.fetch(Note.self, where: #Predicate { $0.tags.contains { $0.id == one } }).map(\.id) == ["n1"])
    }

    @Test func aQueryIsObserved() throws {
        let context = try context()
        let changed = Mutex(false)
        withObservationTracking {
            _ = try? context.fetch(Note.self, where: #Predicate { $0.title < "c" })
        } onChange: {
            changed.withLock { $0 = true }
        }
        context.insert(Note(id: "4", title: "y"))
        let didChange: Bool = changed.withLock { $0 }
        #expect(didChange)
    }
}

/// A context saving on its own: never unless asked, except `mainContext`, after a pause in editing, and as the app stops
/// being active. Serialized, since the app becoming inactive reaches every context at once.
@MainActor @Suite(.serialized)
struct ContextAutosaveTests {
    func context(autosave: LocalDatabase.Context.AutosaveStrategy?) throws -> LocalDatabase.Context {
        LocalDatabase.Context(try LocalDatabase(for: [Note.self], file: nil), autosave: autosave)
    }

    /// Waits up to two seconds for `context` to save every draft.
    func saved(_ context: LocalDatabase.Context) async throws {
        for _ in 0..<200 where context.hasChanges {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func onlyTheMainContextAutosavesUnlessAsked() throws {
        let database = try LocalDatabase(for: [Note.self], file: nil)
        #expect(LocalDatabase.Context(database).autosave == nil, "An editor's Cancel still drops every edit.")
        #expect(database.mainContext.autosave == .whenInactive)
    }

    @Test func whenIdleSavesAfterAPause() async throws {
        let context = try context(autosave: .whenIdle(for: .milliseconds(50)))
        context.insert(Note(id: "1", title: "A"))
        #expect(try context.database.ids().isEmpty, "Nothing is written before the pause.")
        try await saved(context)
        #expect(!context.hasChanges)
        #expect(try context.database.fetch(Note.self, id: "1")?.title == "A")
    }

    @Test func eachChangeRestartsTheWait() async throws {
        let context = try context(autosave: .whenIdle(for: .milliseconds(500)))
        context.database.waitForObservers()
        let transactions = Mutex(0)
        let observer = context.database.observe { _ in transactions.withLock { $0 += 1 } }
        context.insert(Note(id: "1", title: "A"))
        try await Task.sleep(for: .milliseconds(100))
        context.insert(Note(id: "2", title: "B"))
        try await saved(context)
        context.database.waitForObservers()
        let count: Int = transactions.withLock { $0 }
        #expect(count == 1, "A burst of edits saves once, after the last.")
        #expect(try context.database.ids().count == 2)
        withExtendedLifetime(observer) {}
    }

    @Test func turningAutosaveOffCancelsAPendingSave() async throws {
        let context = try context(autosave: .whenIdle(for: .milliseconds(50)))
        context.insert(Note(id: "1", title: "A"))
        context.autosave = nil
        try await Task.sleep(for: .milliseconds(200))
        #expect(try context.database.ids().isEmpty)
        #expect(context.hasChanges, "Kept for save().")
    }

    @Test func aFailedAutosaveKeepsEveryDraftAndTriesAgain() async throws {
        let context = try context(autosave: .whenIdle(for: .milliseconds(20)))
        try context.database.execute(#"CREATE TEMP TRIGGER refuse BEFORE INSERT ON "values" BEGIN SELECT RAISE(ABORT, 'refused'); END"#)
        var heard: [DatabaseError] = []
        context.errorHandlers.append((UUID(), { heard.append($0) }))
        context.insert(Note(id: "1", title: "A"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(context.hasChanges)
        #expect(try context.database.ids().isEmpty)
        if case .table? = heard.first {} else { Issue.record("onDatabaseError heard \(heard), not the refused save") }
        try context.database.execute("DROP TRIGGER refuse")
        context.insert(Note(id: "2", title: "B"))
        try await saved(context)
        #expect(try context.database.ids().count == 2, "The next autosave saved both.")
    }

    #if os(macOS)
    @Test func theAppBecomingInactiveSaves() async throws {
        let waiting = try context(autosave: .whenIdle(for: .seconds(60)))
        let inactive = try context(autosave: .whenInactive)
        let manual = try context(autosave: nil)
        for context in [waiting, inactive, manual] {
            context.insert(Note(id: "1", title: "A"))
        }
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: nil)
        try await saved(waiting)
        try await saved(inactive)
        #expect(!waiting.hasChanges, "Saved on the way out without waiting for the pause.")
        #expect(!inactive.hasChanges)
        #expect(manual.hasChanges, "Saves only when the app calls save().")
    }
    #endif
}

/// A value that encodes as a single string, which no stored value can be.
private struct Code: Codable, Identifiable {
    var id: String
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}
