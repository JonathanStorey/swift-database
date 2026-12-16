import Foundation
@testable import SwiftDatabase
import Testing

/// A batch relates and unrelates values by their ids alone, as an import or a seed that has only ids does, and never
/// inserts a value doing it.
struct BatchReferenceIDTests {
    typealias Folder = ReferenceTests.Folder
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag

    func database() throws -> LocalDatabase {
        let database = try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil)
        try database.transaction { batch in
            batch.insert(Note(id: "n1"))
            batch.insert(Folder(id: "f1"))
            batch.insert(Folder(id: "f2"))
            for id in 1...3 { batch.insert(Tag(id: id)) }
        }
        return database
    }

    @Test func idsAddReferencesInTheOrderGiven() throws {
        let database = try database()
        try database.transaction { batch in
            for id in [2, 1, 3] { batch.insert(id: id, into: "n1", at: \Note.tags) }
            batch.insert(id: "f1", into: "n1", at: \Note.folder)
        }
        #expect(try database.fetch(\Note.tags, of: "n1").map(\.id) == [2, 1, 3])
        #expect(try database.fetch(\Note.folder, of: "n1")?.id == "f1")
        #expect(try database.fetch(\Folder.notes, of: "f1").map(\.id) == ["n1"], "The other side reads the same reference.")
    }

    @Test func aToOneByIDReplacesWhatItHeld() throws {
        let database = try database()
        try database.transaction { $0.insert(id: "f1", into: "n1", at: \Note.folder) }
        try database.transaction { $0.insert(id: "f2", into: "n1", at: \Note.folder) }
        #expect(try database.fetch(\Note.folder, of: "n1")?.id == "f2")
        #expect(try database.fetch(\Folder.notes, of: "f1").map(\.id) == [])
    }

    @Test func idsRemoveReferencesAndKeepBothValues() throws {
        let database = try database()
        try database.transaction { batch in
            for id in 1...3 { batch.insert(id: id, into: "n1", at: \Note.tags) }
            batch.insert(id: "f1", into: "n1", at: \Note.folder)
        }
        try database.transaction { batch in
            batch.remove(id: 2, from: "n1", at: \Note.tags)
            batch.remove(id: "f1", from: "n1", at: \Note.folder)
        }
        #expect(try database.fetch(\Note.tags, of: "n1").map(\.id) == [1, 3])
        #expect(try database.fetch(\Note.folder, of: "n1") == nil)
        #expect(try database.fetch(Tag.self, id: 2) != nil)
        #expect(try database.fetch(Folder.self, id: "f1") != nil)
    }

    @Test func anIDInsertsNoValue() throws {
        let database = try database()
        try database.transaction { $0.insert(id: 9, into: "n2", at: \Note.tags) }
        #expect(try database.fetch(Note.self, id: "n2") == nil, "Only the reference is written.")
        #expect(try database.fetch(Tag.self, id: 9) == nil)
    }

    @Test func aReferenceWhoseValueNeverArrivedIsDeletedAtTheNextOpen() throws {
        let file: URL = URL.temporaryDirectory.appending(components: UUID().uuidString, "Notes.sqlite")
        let types: [any Codable.Type] = [Note.self, Tag.self, Folder.self]
        try LocalDatabase(for: types, file: file).transaction { batch in
            batch.insert(Note(id: "n1"))
            batch.insert(Tag(id: 1))
            batch.insert(id: 1, into: "n1", at: \Note.tags)
            batch.insert(id: 9, into: "n1", at: \Note.tags)
        }
        let reopened = try LocalDatabase(for: types, file: file)
        #expect(try reopened.fetch(\Note.tags, of: "n1").map(\.id) == [1])
        #expect(try reopened.execute(#"SELECT COUNT(*) FROM "references""#).first?.first as? String == "1",
                "The reference to tag 9, which never arrived, is gone.")
    }
}
