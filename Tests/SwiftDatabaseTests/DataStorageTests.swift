import Foundation
import Observation
@testable import SwiftDatabase
import Synchronization
import Testing

/// Preferences stored under a key, holding one-sided references to notes.
private struct Pinned: Codable, Identifiable, Sendable {
    var id: Int = 0
    var isCompact: Bool = false
    @References var notes: [ReferenceTests.Note]
    init(isCompact: Bool = false) { self.isCompact = isCompact }
}

/// A type named as values stored under a key are.
private struct DataStorage_Thing: Codable {}

/// A picture stored under a key.
private struct Wallpaper: Codable {
    @Asset var image: Data? = nil
}

/// Values stored under keys, as `@DataStorage` reads and writes them: apart from every query of their type, one per
/// key and type, saved at once, observed alone, and able to hold assets and one-sided references.
@MainActor
struct DataStorageTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    func context(for types: [any Codable.Type] = [SwiftDatabaseTests.Note.self]) throws -> LocalDatabase.Context {
        LocalDatabase.Context(try LocalDatabase(for: types, file: nil))
    }

    /// Whether `change` tells a view that read what `read` reads.
    func tells(reading read: () -> Void, _ change: () throws -> Void) rethrows -> Bool {
        let changed = Mutex(false)
        withObservationTracking(read) {
            changed.withLock { $0 = true }
        }
        try change()
        return changed.withLock { $0 }
    }

    @Test func aContextStoresAndDeletesAValueUnderAKeyAtOnce() throws {
        let context = try context()
        typealias Plain = SwiftDatabaseTests.Note
        let key: () -> Void = { _ = try? context.fetch(forKey: "draft", default: Plain(id: "1", title: "Default")) }
        #expect(try tells(reading: key) { try context.insert(Plain(id: "1", title: "Stored"), forKey: "draft") })
        #expect(!context.hasChanges, "Saved at once, never drafted.")
        #expect(try context.database.fetch(forKey: "draft", default: Plain(id: "1", title: "Default")).title == "Stored")
        try context.insert(Plain(id: "1", title: "Work"), forKey: "draft", in: "work")
        #expect(try context.fetch(forKey: "draft", default: Plain(id: "1", title: "Default"), in: "work").title == "Work")
        #expect(try tells(reading: key) { try context.delete(Plain.self, forKey: "draft") })
        #expect(try context.fetch(forKey: "draft", default: Plain(id: "1", title: "Default")).title == "Default")
        #expect(try context.fetch(forKey: "draft", default: Plain(id: "1", title: "Default"), in: "work").title == "Work", "Another zone keeps its own.")
        #expect(throws: DatabaseError.self) { try context.insert(Wallpaper(), forKey: "unregistered") }
        #expect(throws: DatabaseError.self) { try context.delete(Wallpaper.self, forKey: "unregistered") }
    }

    @Test func aStoredValueIsApartFromEveryQuery() throws {
        let context = try context()
        typealias Plain = SwiftDatabaseTests.Note
        #expect(try context.fetch(forKey: "draft", default: Plain(id: "1", title: "Default")).title == "Default")
        try context.database.transaction { $0.insert(Plain(id: "1", title: "Stored"), forKey: "draft") }
        #expect(try context.fetch(forKey: "draft", default: Plain(id: "1", title: "Default")).title == "Stored")
        #expect(try context.database.fetch(forKey: "draft", default: Plain(id: "1", title: "Default")).title == "Stored")
        #expect(try context.fetch(Plain.self).isEmpty, "No query reads it.")
        #expect(try context.fetch(Plain.self, id: "1") == nil, "Nor does its id name it.")
        #expect(try context.fetchCount(Plain.self) == 0)
        #expect(try context.database.fetch(Plain.self, in: "Default").isEmpty)
        let rows: [[String?]] = try context.database.text(#"SELECT zone, type, id FROM "values""#)
        #expect(rows == [["Default", "DataStorage_Note", #""draft""#]])
    }

    @Test func keysArePerTypeAndZone() throws {
        let context = try context(for: [SwiftDatabaseTests.Note.self, Pinned.self])
        try context.database.transaction { batch in
            batch.insert(SwiftDatabaseTests.Note(id: "1", title: "Note"), forKey: "main")
            batch.insert(Pinned(isCompact: true), forKey: "main")
            batch.insert(Pinned(isCompact: false), forKey: "main", in: "work")
        }
        #expect(try context.fetch(forKey: "main", default: SwiftDatabaseTests.Note(id: "", title: "")).title == "Note")
        #expect(try context.fetch(forKey: "main", default: Pinned()).isCompact)
        #expect(try context.fetch(forKey: "main", default: Pinned(isCompact: true), in: "work").isCompact == false)
        #expect(try context.fetch(forKey: "other", default: Pinned(isCompact: true)).isCompact, "Another key reads its default.")
    }

    @Test func anUnregisteredTypeIsRefused() throws {
        let context = try context()
        #expect(throws: DatabaseError.self) { try context.database.transaction { $0.insert(Pinned(), forKey: "main") } }
        #expect(throws: DatabaseError.self) { try context.insert(Pinned(), forKey: "main", zone: nil) }
        #expect(throws: DatabaseError.self) { try context.fetch(forKey: "main", default: Pinned()) }
        #expect(throws: DatabaseError.self) { try context.database.fetch(forKey: "main", default: Pinned()) }
        #expect(try context.database.text(#"SELECT id FROM "values""#).isEmpty)
    }

    @Test func theWrapperSavesAtOnceAndNeverDrafts() throws {
        let context = try context(for: [Pinned.self])
        try context.insert(Pinned(isCompact: true), forKey: "main", zone: nil)
        #expect(!context.hasChanges)
        #expect(try context.database.fetch(forKey: "main", default: Pinned()).isCompact, "Saved.")
        context.rollback()
        #expect(try context.fetch(forKey: "main", default: Pinned()).isCompact, "Rollback leaves it.")
        try context.database.transaction { $0.delete(Pinned.self, forKey: "main") }
        #expect(try context.database.fetch(forKey: "main", default: Pinned()).isCompact == false, "Deleted, so the default.")
        #expect(try context.fetch(forKey: "main", default: Pinned()).isCompact == false)
    }

    @Test func aReaderHearsOnlyItsKey() throws {
        let context = try context(for: [SwiftDatabaseTests.Note.self, Pinned.self])
        let main: () -> Void = { _ = try? context.fetch(forKey: "main", default: Pinned()) }
        #expect(!tells(reading: main) { try? context.insert(Pinned(isCompact: true), forKey: "other", zone: nil) }, "Another key.")
        #expect(!tells(reading: main) { context.insert(SwiftDatabaseTests.Note(id: "1", title: "A")) }, "A value.")
        #expect(tells(reading: main) { try? context.insert(Pinned(isCompact: true), forKey: "main", zone: nil) }, "Told at once.")
        #expect(!tells(reading: main) { try? context.insert(Pinned(isCompact: true), forKey: "main", zone: nil) }, "Stored as it is.")
        let list: () -> Void = { _ = try? context.fetch(SwiftDatabaseTests.Note.self) }
        #expect(!tells(reading: list) { try? context.insert(Pinned(isCompact: false), forKey: "main", zone: nil) }, "No list hears it.")
    }

    @Test func itHoldsOneSidedReferences() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self, Pinned.self])
        let pinned: Pinned = try context.fetch(forKey: "main", default: Pinned())
        try context.insert(Note(id: "n1"), into: pinned.notes)
        let read: Pinned = try context.fetch(forKey: "main", default: Pinned())
        #expect(try context.fetch(read.notes).map(\.id) == ["n1"])
        #expect(try context.fetch(pinned.notes).map(\.id) == ["n1"], "The default it read is stored under the key too.")
        #expect(try context.fetch(Pinned.self).isEmpty, "Stored with it, not as a value of its type.")
        try context.save()
        #expect(try context.database.fetch(forKey: "main", default: Pinned()).$notes == read.$notes)
        #expect(try context.fetch(read.notes).map(\.id) == ["n1"], "Saved.")
        try context.delete(Note.self, id: "n1")
        #expect(try context.fetch(read.notes).isEmpty, "A deleted target leaves it.")
        try context.insert(Note(id: "n2"), into: read.notes)
        try context.save()
        try context.database.transaction { $0.delete(Pinned.self, forKey: "main") }
        #expect(try context.database.fetch(Note.self, id: "n2") != nil, "Deleting it nullifies, leaving the note.")
        #expect(try ContextReferenceTests().savedReferences(in: context) == 0)
    }

    @Test func aBatchAddsAndRemovesItsReferences() throws {
        let database = try LocalDatabase(for: [Note.self, Tag.self, Folder.self, Pinned.self], file: nil)
        let pinned: Pinned = try database.fetch(forKey: "main", default: Pinned(isCompact: true))
        try database.transaction { try $0.insert(Note(id: "n1"), into: pinned.notes) }
        let stored: Pinned = try database.fetch(forKey: "main", default: Pinned())
        // A key path names a value by its id, so a value under a key is read through its own address.
        let context = LocalDatabase.Context(database)
        #expect(try context.fetch(stored.notes).map(\.id) == ["n1"])
        #expect(stored.isCompact, "The default was saved with its first reference.")
        #expect(try database.fetch(Pinned.self, id: 0) == nil, "Not a value of its type.")
        try database.transaction { try $0.remove(Note(id: "n1"), from: stored.notes) }
        #expect(try context.fetch(stored.notes).isEmpty)
        #expect(try database.fetch(Note.self, id: "n1") != nil, "Both values stay.")
    }

    @Test func aRelationshipIsRefused() throws {
        let context = try context(for: [Note.self, Tag.self, Folder.self])
        let favorite: Tag = try context.fetch(forKey: "favorite", default: Tag(id: 9))
        #expect(throws: DatabaseError.self, "Note.tags answers Tag.notes, and names Tag, not the stored tag.") {
            try context.insert(Note(id: "n1"), into: favorite.notes)
        }
    }

    @Test func itHoldsAssets() throws {
        let context = try context(for: [Wallpaper.self])
        let bytes = Data("picture".utf8)
        try context.database.transaction { $0.insert(Wallpaper(image: bytes), forKey: "home") }
        let stored: [[String?]] = try context.database.text(#"SELECT value ->> '$.image' FROM "values""#)
        #expect(stored == [[bytes.assetName]], "The row holds only the file's name.")
        #expect(try context.fetch(forKey: "home", default: Wallpaper()).image == bytes)
    }

    @Test func aTypeNamedAsStoredValuesAreIsRefused() throws {
        let error = try #require(#expect(throws: DatabaseError.self) { try LocalDatabase(for: [DataStorage_Thing.self], file: nil) })
        #expect(error.schemaMessage?.contains("DataStorage_Thing") == true)
    }

    @Test func eachTypeIsDescribedForTheServerUnderBothNames() throws {
        let database = try LocalDatabase(for: [Pinned.self, Note.self, Tag.self, Folder.self], file: nil)
        #expect(database.serverSchemas["DataStorage_Pinned"] != nil)
        #expect(database.serverSchemas["DataStorage_Reference"] == nil, "References are never stored under a key.")
        #expect(database.types["DataStorage_Pinned"] == nil, "Validated as its type.")
    }

    @Test func onlyOneSidedReferencesAreHeldUnderAKey() throws {
        let relationships = try LocalDatabase(for: [Pinned.self, Note.self, Tag.self, Folder.self], file: nil).schemas.relationships()
        #expect(relationships["DataStorage_Pinned.notes"].map { $0.isMany && $0.inverse == nil } == true)
        #expect(relationships["DataStorage_Note.related"].map { $0.isMany && $0.inverse == nil } == true, "One-sided.")
        #expect(relationships["DataStorage_Note.tags"] == nil, "Tag.notes answers it, and would find a stored note among a tag's notes.")
        #expect(relationships["DataStorage_Tag.notes"] == nil, "It answers Note.tags, whose targets are tags, not a stored tag.")
        #expect(relationships["DataStorage_Note.folder"] == nil, "It answers Folder.notes.")
    }
}
