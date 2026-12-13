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
        @Reference(from: \Shelf.books) var shelf: Reference<Shelf>
        @Relationships var authors: [Author]
        init(id: String) { self.id = id }
    }

    struct Author: Codable, Hashable, Identifiable {
        var id: Int
        @Relationships(from: \Book.authors) var books: [Book]
        init(id: Int) { self.id = id }
    }

    func context() throws -> LocalDatabase.Context {
        LocalDatabase.Context(try LocalDatabase(for: [Shelf.self, Book.self, Author.self], file: nil))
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

        let database = try LocalDatabase(for: [Shelf.self, Book.self, Author.self], file: nil)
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

    @Test func withoutAContextAModelChangesNothing() {
        #expect(!Shelf(id: "s1").$books.insert(Book(id: "b1")), "Outside a view there is no context, which is a runtime warning.")
        #expect(!Shelf(id: "s1").$books.remove(Book(id: "b1")))
    }

    #if canImport(SwiftUI)
    /// What a view's body saw.
    final class Seen {
        var books: [[String]] = []
        var isLive: [Bool] = []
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
    #endif
}
