import Foundation
@testable import SwiftDatabase
import Testing
import Versioning
#if canImport(SwiftUI)
import SwiftUI
#endif

/// `@Relationships`: empty in a model, described by its type, written through a context, and live in a view.
@MainActor
struct RelationshipsTests {
    // A shelf's books cascade, answered by each book's one shelf. A book's authors are many-to-many, answered by each
    // author's books.
    struct Shelf: Codable, Hashable, Identifiable {
        var id: String
        @Relationships(deleteRule: .cascade) var books: [Book]
        init(id: String) { self.id = id }
    }

    struct Book: Codable, Hashable, Identifiable {
        var id: String
        var title: String = ""
        @Reference(from: \Shelf.books) var shelf: Reference<Shelf>
        @Relationships var authors: [Author]
        @Relationships(deleteRule: .deleteOrphans) var tags: [Tag]
        init(id: String) { self.id = id }
    }

    struct Tag: Codable, Hashable, Identifiable {
        var id: String
        @Relationships(from: \Book.tags) var books: [Book]
        init(id: String) { self.id = id }
    }

    struct Author: Codable, Hashable, Identifiable {
        var id: Int
        @Relationships(from: \Book.authors) var books: [Book]
        init(id: Int) { self.id = id }
    }

    func context() throws -> LocalDatabase.Context {
        LocalDatabase.Context(try LocalDatabase(for: [Shelf.self, Book.self, Author.self, Tag.self], file: nil))
    }

    @Test func aModelHoldsNoValuesButKnowsItsProperty() {
        let shelf = Shelf(id: "s1")
        #expect(shelf.books.isEmpty)
        #expect(shelf.$books.isEmpty && shelf.$books.count == 0)
        #expect(!shelf.$books.isLive)
        #expect(shelf.$books.deleteRule == .cascade)
        #expect(shelf.$books.inverse == nil)
        #expect(Author(id: 1).$books.inverse == "authors")
        #expect(Author(id: 1).$books.deleteRule == .nullify)
        #expect(shelf.$books.references.source?.name == "Shelf.books", "A value made in code names itself as the holder.")
    }

    @Test func theJSONLeavesItOut() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(Shelf(id: "s1")), as: UTF8.self) == #"{"id":"s1"}"#)
        let decoded: Shelf = try JSONDecoder().decode(Shelf.self, from: Data(#"{"id":"s1"}"#.utf8))
        #expect(decoded.$books.deleteRule == .cascade, "The rule is the type's, so decoding keeps it.")
        #expect(decoded == Shelf(id: "s1"))
    }

    @Test func theSchemaDescribesItBeforeAnyValueExists() throws {
        let shelf: String = try JSONSchema(for: Shelf.self).description
        #expect(shelf.contains(#""x-delete-rule":"cascade","x-reference":"Shelf.books: References<Book>""#), "\(shelf)")
        let author: String = try JSONSchema(for: Author.self).description
        #expect(author.contains(#""x-reference":"Author.books: References<Book>","x-source":"authors""#), "\(author)")

        let database = try LocalDatabase(for: [Shelf.self, Book.self, Author.self, Tag.self], file: nil)
        #expect(database.relationships["Shelf.books"]?.kind == .oneToMany)
        #expect(database.relationships["Shelf.books"]?.deleteRule == .cascade)
        #expect(database.relationships["Book.authors"]?.kind == .manyToMany)
        #expect(database.relationships["Author.books"]?.inverse == "authors")
        #expect(try JSONSchema(for: Shelf.self).referenceNames == ["books"])
    }

    @Test func insertAndRemoveGoThroughAContext() throws {
        let context = try context()
        let shelf = Shelf(id: "s1")
        #expect(try shelf.$books.insert(Book(id: "b1"), using: context))
        #expect(try shelf.$books.insert(Book(id: "b2"), using: context))
        #expect(try !shelf.$books.insert(Book(id: "b1"), using: context), "A book already here keeps its place.")
        #expect(try context.fetch(shelf.$books).map(\.id) == ["b1", "b2"])
        #expect(try context.fetch(Shelf.self, id: "s1") != nil, "The shelf is inserted with its first book.")
        let fetched: Book = try #require(try context.fetch(Book.self, id: "b2"))
        #expect(try context.fetch(fetched.shelf)?.id == "s1", "The other side reads it.")

        #expect(try shelf.$books.remove(Book(id: "b1"), using: context))
        #expect(try !shelf.$books.remove(Book(id: "b1"), using: context))
        #expect(try context.fetch(shelf.$books).map(\.id) == ["b2"])
        #expect(try context.fetch(Book.self, id: "b1") != nil, "Both values stay.")
    }

    @Test func aFetchedValueCarriesItsReferences() throws {
        let context = try context()
        try Shelf(id: "s1").$books.insert(Book(id: "b1"), using: context)
        try context.save()
        let fetched: Shelf = try #require(try context.database.fetch(Shelf.self, id: "s1"))
        #expect(fetched.books.isEmpty, "A model never holds the values.")
        #expect(fetched.$books.references.ids == ["b1"], "Decoding filled its references.")
        #expect(fetched.$books.deleteRule == .cascade)
    }

    @Test func manyToManyReadsFromEitherSide() throws {
        let context = try context()
        try Book(id: "b1").$authors.insert(Author(id: 1), using: context)
        try Author(id: 2).$books.insert(Book(id: "b1"), using: context)
        let book: Book = try #require(try context.fetch(Book.self, id: "b1"))
        #expect(try context.fetch(book.$authors).map(\.id) == [1, 2])
        let author: Author = try #require(try context.fetch(Author.self, id: 1))
        #expect(try context.fetch(author.$books).map(\.id) == ["b1"])
    }

    @Test func deletingTheHolderCascades() throws {
        let context = try context()
        try Shelf(id: "s1").$books.insert(Book(id: "b1"), using: context)
        try context.save()
        _ = try context.delete(Shelf.self, id: "s1")
        try context.save()
        #expect(try context.database.fetch(Book.self, id: "b1") == nil)
    }

    @Test func aKeyPathNamesItsProperty() {
        #expect((\Shelf.$books).relationshipEnd().map { [$0.type, $0.path] } == ["Shelf", "books"])
        #expect((\Author.$books).relationshipEnd().map { [$0.type, $0.path] } == ["Author", "books"])
    }

    @Test func aHoldersRelationshipsReadByIDAlone() throws {
        let context = try context()
        try Book(id: "b1").$authors.insert(Author(id: 1), using: context)
        try Book(id: "b2").$authors.insert(Author(id: 1), using: context)
        #expect(try context.fetch(\Author.$books, of: 1).map(\.id) == ["b1", "b2"], "Drafts included.")
        #expect(try context.fetch(\Book.$authors, of: "b1").map(\.id) == [1])
        try context.save()
        #expect(try context.database.fetch(\Author.$books, of: 1).map(\.id) == ["b1", "b2"])
        #expect(try context.database.fetch(\Author.$books, of: 9).isEmpty)
    }

    @Test func aPredicateReadsTheIDs() throws {
        let context = try context()
        try Book(id: "b1").$authors.insert(Author(id: 1), using: context)
        try Book(id: "b2").$authors.insert(Author(id: 2), using: context)
        try context.database.transaction { $0.insert(Book(id: "b3")) }
        try context.save()
        let database: LocalDatabase = context.database
        let one: Int = 1
        #expect(try database.fetch(Book.self, where: #Predicate { $0.$authors.ids.contains(one) }).map(\.id) == ["b1"])
        #expect(try database.fetch(Book.self, where: #Predicate { $0.$authors.ids.contains { $0 == one } }).map(\.id) == ["b1"])
        #expect(try database.fetch(Book.self, where: #Predicate { $0.$authors.ids.isEmpty }).map(\.id) == ["b3"])
        #expect(try database.fetch(Author.self, where: #Predicate { $0.$books.ids.contains("b2") }).map(\.id) == [2], "From the answering side.")
        #expect(try context.fetch(Book.self, where: #Predicate { !$0.$authors.ids.contains(one) }).map(\.id).sorted() == ["b2", "b3"])
    }

    @Test func aContextWritesByKeyPath() throws {
        let context = try context()
        let shelf = Shelf(id: "s1")
        try context.insert(Book(id: "b1"), into: shelf, at: \.$books)
        try context.insert(Book(id: "b2"), into: shelf, at: \.$books)
        try context.remove(Book(id: "b1"), from: shelf, at: \.$books)
        #expect(try context.fetch(shelf.$books).map(\.id) == ["b2"])
    }

    @Test func aBatchWritesByKeyPathAndID() throws {
        let database = try LocalDatabase(for: [Shelf.self, Book.self, Author.self, Tag.self], file: nil)
        let shelf = Shelf(id: "s1")
        try database.transaction { batch in
            batch.insert(Book(id: "b1"), into: shelf, at: \.$books)
            batch.insert(Book(id: "b2"))
            batch.insert(id: "b2", into: "s1", at: \Shelf.$books)
            batch.insert(Book(id: "b3"), into: shelf, at: \.$books)
        }
        #expect(try database.fetch(\Shelf.$books, of: "s1").map(\.id) == ["b1", "b2", "b3"])
        try database.transaction { batch in
            batch.remove(Book(id: "b1"), from: shelf, at: \.$books)
            batch.remove(id: "b3", from: "s1", at: \Shelf.$books)
        }
        #expect(try database.fetch(\Shelf.$books, of: "s1").map(\.id) == ["b2"])
        #expect(try database.fetch(Book.self, id: "b1") != nil, "Both values stay.")
    }

    @Test func removingFromADeleteOrphansPropertyDeletesWhatNothingHoldsAtSave() throws {
        let context = try context()
        let (one, two) = (Book(id: "b1"), Book(id: "b2"))
        try one.$tags.insert(Tag(id: "lone"), using: context)
        try one.$tags.insert(Tag(id: "shared"), using: context)
        try two.$tags.insert(Tag(id: "shared"), using: context)
        try context.save()

        try one.$tags.remove(Tag(id: "lone"), using: context)
        try one.$tags.remove(Tag(id: "shared"), using: context)
        #expect(try context.fetch(Tag.self, id: "lone") != nil, "Checked at save, not at the remove.")
        try context.save()
        #expect(try context.fetch(Tag.self, id: "lone") == nil, "Nothing holds it.")
        #expect(try context.fetch(Tag.self, id: "shared") != nil, "Another book holds it.")
    }

    @Test func aValueMovedWithinOneSaveStays() throws {
        let context = try context()
        let (one, two) = (Book(id: "b1"), Book(id: "b2"))
        try one.$tags.insert(Tag(id: "t"), using: context)
        try context.insert(two)
        try context.save()

        try one.$tags.remove(Tag(id: "t"), using: context)
        try two.$tags.insert(Tag(id: "t"), using: context)
        try context.save()
        #expect(try context.fetch(Tag.self, id: "t") != nil)
        #expect(try context.fetch(\Book.$tags, of: "b2").map(\.id) == ["t"])
    }

    @Test func removingFromOtherRulesKeepsBothValues() throws {
        let context = try context()
        let book = Book(id: "b1")
        try book.$authors.insert(Author(id: 1), using: context)
        try Shelf(id: "s1").$books.insert(book, using: context)
        try context.save()
        try book.$authors.remove(Author(id: 1), using: context)
        try Shelf(id: "s1").$books.remove(book, using: context)
        try context.save()
        #expect(try context.fetch(Author.self, id: 1) != nil, ".nullify")
        #expect(try context.fetch(Book.self, id: "b1") != nil, ".cascade is for deleting the holder only.")
    }

    @Test func aBatchRemoveDeletesOrphansAtTheEndOfItsTransaction() throws {
        let database = try LocalDatabase(for: [Shelf.self, Book.self, Author.self, Tag.self], file: nil)
        try database.transaction { batch in
            batch.insert(Tag(id: "t"), into: Book(id: "b1"), at: \.$tags)
            batch.insert(Tag(id: "u"), into: Book(id: "b1"), at: \.$tags)
            batch.insert(Book(id: "b2"))
        }
        try database.transaction { batch in
            batch.remove(id: "t", from: "b1", at: \Book.$tags)
            batch.remove(id: "u", from: "b1", at: \Book.$tags)
            batch.insert(id: "u", into: "b2", at: \Book.$tags)
        }
        #expect(try database.fetch(Tag.self, id: "t") == nil)
        #expect(try database.fetch(Tag.self, id: "u") != nil, "Moved in the same transaction.")
    }

    @Test func withoutAContextAModelChangesNothing() {
        #expect(!Shelf(id: "s1").$books.insert(Book(id: "b1")), "Outside a view there is no context, which is a runtime warning.")
        #expect(!Shelf(id: "s1").$books.remove(Book(id: "b1")))
    }

    #if canImport(SwiftUI)
    /// What a view's body saw.
    final class Seen {
        var books: [[String]] = []
        var isLive: [Bool] = []
        var bindings: [Binding<Book>] = []
    }

    /// The same attribute as the model, bare, set from the model's `$books`.
    struct ShelfBooks: View {
        @Relationships var books: [Book]
        let seen: Seen

        init(shelf: Shelf, seen: Seen) {
            _books = shelf.$books
            self.seen = seen
        }

        var body: some View {
            let _ = seen.books.append(books.map(\.id))
            let _ = seen.isLive.append($books.isLive)
            ForEach($books) { Text($0.id) }
        }
    }

    @Test func aViewHandedTheModelsRelationshipsReadsThemLive() throws {
        let context = try context()
        let shelf = Shelf(id: "s1")
        try shelf.$books.insert(Book(id: "b1"), using: context)
        try shelf.$books.insert(Book(id: "b2"), using: context)

        let seen = Seen()
        _ = ImageRenderer(content: ShelfBooks(shelf: shelf, seen: seen).databaseContext(context)).cgImage
        #expect(seen.books.last == ["b1", "b2"], "Drafts included.")
        #expect(seen.isLive.last == true)

        let none = Seen()
        _ = ImageRenderer(content: ShelfBooks(shelf: shelf, seen: none)).cgImage
        #expect(none.books.last == [], "Without a context there are no values.")
        #expect(none.isLive.last == false)
    }

    /// Each book as a binding, in a `ForEach` and in a `List`.
    struct EditableBooks: View {
        @Relationships var books: [Book]
        let seen: Seen

        init(shelf: Shelf, seen: Seen) {
            _books = shelf.$books
            self.seen = seen
        }

        var body: some View {
            ForEach($books) { $book in
                let _ = seen.bindings.append($book)
                TextField("Title", text: $book.title)
            }
            List($books) { $book in Text(book.title) }
        }
    }

    @Test func eachValueIsABindingFoundByIdThatDraftsEdits() throws {
        let context = try context()
        let shelf = Shelf(id: "s1")
        try shelf.$books.insert(Book(id: "b1"), using: context)
        try shelf.$books.insert(Book(id: "b2"), using: context)

        let seen = Seen()
        _ = ImageRenderer(content: EditableBooks(shelf: shelf, seen: seen).databaseContext(context)).cgImage
        let bindings: [Binding<Book>] = Array(seen.bindings.prefix(2))
        #expect(bindings.map(\.wrappedValue.id) == ["b1", "b2"])

        bindings[1].wrappedValue.title = "Edited"
        #expect(try context.fetch(Book.self, id: "b2")?.title == "Edited", "An edit drafts the value itself.")

        _ = try shelf.$books.remove(Book(id: "b1"), using: context)
        #expect(bindings[1].wrappedValue.id == "b2", "Found by id, not position.")
        #expect(bindings[0].wrappedValue.id == "b1", "A value no longer held reads as last seen.")

        bindings[1].wrappedValue = Book(id: "b9")
        #expect(try context.fetch(Book.self, id: "b9") == nil, "Changing the id changes nothing, which is a runtime warning.")
        #expect(try context.fetch(Book.self, id: "b2")?.title == "Edited")
    }
    #endif
}
