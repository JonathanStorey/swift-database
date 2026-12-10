import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// References written through a batch, and the references the database repairs after a server's changes.
struct BatchReferenceTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder
    typealias Contact = RelationshipTests.Contact

    func database() throws -> TaggedDatabase {
        try TaggedDatabase(for: [Note.self, Tag.self, Folder.self], file: nil)
    }

    /// How many references are saved, not counting removals waiting to be sent.
    func savedReferences(in database: TaggedDatabase) throws -> Int {
        Int(try database.text(#"SELECT count(*) FROM "values" WHERE id ->> '$.type' = 'Reference' AND value IS NOT NULL"#).first?.first.flatMap(\.self) ?? "") ?? -1
    }

    @Test func addingFromEitherSideIsOneReferenceAndInsertsBothValues() throws {
        let database = try database()
        try database.transaction { batch in
            batch.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags)
            batch.insert(Note(id: "n1"), into: Tag(id: 1), at: \.notes)
        }
        #expect(try savedReferences(in: database) == 1)
        #expect(try database.fetch(Note.self, id: "n1").map { $0.tags.ids } == [1])
        #expect(try database.fetch(Tag.self, id: 1).map { $0.notes.ids } == ["n1"])
    }

    @Test func aListReadsEachValuesOwnReferences() throws {
        let contact: (Int) -> Contact = { try! JSONDecoder().decode(Contact.self, from: Data(#"{"id":\#($0)}"#.utf8)) }
        let database = try TaggedDatabase(for: [Note.self, Tag.self, Folder.self, Contact.self], file: nil)
        try database.transaction { batch in
            batch.insert(Note(id: "n1"), into: Folder(id: "f1"), at: \.notes)
            batch.insert(Note(id: "n2"), into: Folder(id: "f2"), at: \.notes)
            batch.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags)
            batch.insert(Tag(id: 2), into: Note(id: "n1"), at: \.tags)
            batch.insert(Tag(id: 2), into: Note(id: "n2"), at: \.tags)
            batch.insert(Note(id: "n2"), into: Note(id: "n1"), at: \.related)
            batch.insert(Note(id: "n3"), into: Note(id: "n3"), at: \.related)
            batch.insert(contact(2), into: contact(1), at: \.friends)
        }
        let notes: [String: Note] = Dictionary(uniqueKeysWithValues: try database.fetch(Note.self).map { ($0.id, $0) })
        #expect(notes.mapValues(\.folder.id) == ["n1": "f1", "n2": "f2", "n3": nil])
        #expect(notes.mapValues(\.tags.ids) == ["n1": [1, 2], "n2": [2], "n3": []])
        #expect(notes.mapValues(\.related.ids) == ["n1": ["n2"], "n2": [], "n3": ["n3"]], "A value related to itself reads it once.")
        #expect(try database.fetch(Tag.self).map(\.notes.ids) == [["n1"], ["n1", "n2"]])
        #expect(try database.fetch(Contact.self).map(\.friends.ids) == [[2], [1]], "A property that is its own other side reads from either end.")
    }

    @Test func addingANoteToAnotherFolderMovesIt() throws {
        let database = try database()
        try database.transaction { $0.insert(Note(id: "n1"), into: Folder(id: "f1"), at: \.notes) }
        try database.transaction { $0.insert(Note(id: "n1"), into: Folder(id: "f2"), at: \.notes) }
        #expect(try database.fetch(Note.self, id: "n1")?.folder.id == "f2")
        #expect(try database.fetch(Folder.self, id: "f1")?.notes.isEmpty == true)
        try database.transaction { $0.insert(Folder(id: "f3"), into: Note(id: "n1"), at: \.folder) }
        #expect(try database.fetch(Folder.self, id: "f2")?.notes.isEmpty == true, "Setting the note's own side moves it too.")
        #expect(try savedReferences(in: database) == 1)
    }

    @Test func aReferenceAddedAgainKeepsItsPlace() throws {
        let database = try database()
        try database.transaction { batch in
            batch.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags)
            batch.insert(Tag(id: 2), into: Note(id: "n1"), at: \.tags)
        }
        try database.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        #expect(try database.fetch(Note.self, id: "n1").map { $0.tags.ids } == [1, 2])
    }

    @Test func removingAndAddingAgainMovesAReferenceToTheEnd() throws {
        let database = try database()
        try database.transaction { batch in
            for id in [1, 2, 3] { batch.insert(Tag(id: id), into: Note(id: "n1"), at: \.tags) }
        }
        try database.transaction { batch in
            batch.remove(Tag(id: 1), from: Note(id: "n1"), at: \.tags)
            batch.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags)
        }
        #expect(try database.fetch(Note.self, id: "n1").map { $0.tags.ids } == [2, 3, 1])
    }

    @Test func removeKeepsBothValues() throws {
        let database = try database()
        try database.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        try database.transaction { $0.remove(Tag(id: 1), from: Note(id: "n1"), at: \.tags) }
        #expect(try savedReferences(in: database) == 0)
        #expect(try database.fetch(Note.self, id: "n1") != nil)
        #expect(try database.fetch(Tag.self, id: 1) != nil)
    }

    @Test func aReferenceThatCannotBeMadeThrowsAndSavesNothing() throws {
        let contacts = try TaggedDatabase(for: [Contact.self], file: nil)
        let contact: Contact = try JSONDecoder().decode(Contact.self, from: Data(#"{"id":1}"#.utf8))
        let error = #expect(throws: DatabaseError.self) {
            try contacts.transaction { batch in
                batch.insert(contact)
                batch.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags)
            }
        }
        #expect(error?.schemaMessage == "Note.tags is not a @Reference or @References property pointing at Tag.", "Note is not registered.")
        #expect(try contacts.ids().isEmpty)

        let itself = #expect(throws: DatabaseError.self) { try contacts.transaction { $0.insert(contact, into: contact, at: \.friends) } }
        #expect(itself?.schemaMessage == "Contact.friends cannot relate a value to itself.")
    }

    @Test func aValueAServerDeletesLeavesNoReferencesWithoutAContext() throws {
        let database = try database()
        try database.save(server: [server(#"{"id":"n1"}"#, tag: "01")])
        try database.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        try database.save(server: [removal("n1")])
        #expect(try savedReferences(in: database) == 0)
        #expect(try database.fetch(Tag.self, id: 1)?.notes.isEmpty == true)
        #expect(try database.fetch(Tag.self, id: 1) != nil, "A sync never cascades.")
    }

    @Test func aRevertedNewValueLeavesNoReferences() throws {
        let database = try database()
        try database.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        _ = try database.apply([.revert(TaggedDatabase.Snapshot.ID(Note.self, id: "n1"))])
        #expect(try database.fetch(Note.self, id: "n1") == nil, "Never synced, so reverting deletes it.")
        #expect(try savedReferences(in: database) == 0)
    }

    @Test func aReferenceWithoutItsValueIsDeletedAfterASync() async throws {
        let database = try database()
        try database.transaction { $0.insert(Tag(id: 1), into: Note(id: "n1"), at: \.tags) }
        _ = try database.execute(#"DELETE FROM "values" WHERE id ->> '$.type' = 'Note'"#)
        try await database.sync()
        #expect(try savedReferences(in: database) == 0)
        #expect(try database.fetch(Tag.self, id: 1) != nil)
    }

    @Test func aServerSeesEachPropertysRules() throws {
        let database = try database()
        let relationships = TaggedDatabase.Session(database: database).relationships
        #expect(relationships.filter { !$0.key.isStorageName }.count == 5, "Besides those of values stored under keys.")
        let notes = try #require(relationships["Folder.notes"])
        #expect(notes.target == "Note" && notes.inverse == "folder" && notes.kind == .oneToMany && notes.deleteRule == .cascade)
        let related = try #require(relationships["Note.related"])
        #expect(related.inverse == nil && related.kind == .toMany && related.deleteRule == .nullify)
    }
}
