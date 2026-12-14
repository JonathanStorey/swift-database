import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

private struct Item: Codable, Identifiable {
    /// Computed, so no query can read it in SQL.
    var titleLength: Int { title.count }

    enum Priority: String, Codable, CaseIterable {
        case low, high
    }

    struct Place: Codable, Equatable {
        var city: String
        var isOpen: Bool
    }

    var id: UUID
    var title: String
    var subtitle: String?
    var rank: Int
    var big: Int64
    var score: Double
    var isPinned: Bool
    var isArchived: Bool
    var priority: Priority
    var due: Date
    var place: Place
    var labels: [String]
    var stops: [Place]
    var address: Place?
}

/// `JSONFilter` run as SQL by `rows(of:where:in:)` selects exactly the values `Predicate.evaluate` accepts.
struct FilterSQLTests {
    /// Values at the edges: missing optionals, zero and negatives, integers past `Double`'s precision, empty,
    /// non-ASCII and decomposed text, the earliest and latest dates, and empty and full lists.
    fileprivate static let items: [Item] = {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let titles = ["", "A", "B", "a", "b", "\u{E9}", "e\u{301}", "Zebra", "\u{1F600}"]
        let ranks = [Int.min, -1, 0, 1, 2, 3, 42, Int.max]
        let bigs: [Int64] = [0, 9_007_199_254_740_992, 9_007_199_254_740_993, Int64.max]
        return titles.enumerated().map { index, title in
            Item(
                id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))!,
                title: title,
                subtitle: index.isMultiple(of: 2) ? nil : title,
                rank: ranks[index % ranks.count],
                big: bigs[index % bigs.count],
                score: [-1.5, 0, 0.25, 1e300][index % 4],
                isPinned: index.isMultiple(of: 2),
                isArchived: index.isMultiple(of: 3),
                priority: index.isMultiple(of: 2) ? .low : .high,
                due: [Date.distantPast, start, Date.distantFuture][index % 3],
                place: Item.Place(city: index < 4 ? "Austin" : "Boston", isOpen: index.isMultiple(of: 3)),
                labels: Array(["A", "B", "\u{E9}"].prefix(index % 4)),
                stops: index.isMultiple(of: 3) ? [] : [Item.Place(city: "Austin", isOpen: index.isMultiple(of: 2)), Item.Place(city: title, isOpen: false)],
                address: index.isMultiple(of: 4) ? nil : Item.Place(city: index.isMultiple(of: 2) ? "Austin" : "", isOpen: true)
            )
        }
    }()

    /// Every operator in both orders, logic nested three deep, `nil` checks, constant and stored lists, conditions on
    /// elements, optional chaining, text that only canonical equivalence calls equal, and `String` methods, which
    /// match characters, so `"e\u{301}"` neither contains nor starts with `"e"`, and every string contains `""`.
    fileprivate static let predicates: [Predicate<Item>] = {
        let high = Item.Priority.high
        let cutoff = Date(timeIntervalSinceReferenceDate: 0)
        let edge: Int64 = 9_007_199_254_740_992
        let ranks = [0, 2, 42]
        let none: [Int] = []
        let titles = ["A", "\u{E9}"]
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let search = "e"
        var predicates: [Predicate<Item>] = [
            #Predicate { $0.title.contains("") },
            #Predicate { $0.title.contains(search) },
            #Predicate { $0.title.contains("\u{E9}") },
            #Predicate { $0.title.contains("A") },
            #Predicate { !$0.title.contains("b") },
            #Predicate { $0.title.starts(with: "") },
            #Predicate { $0.title.starts(with: search) },
            #Predicate { $0.title.starts(with: "Ze") },
            #Predicate { $0.labels.contains { $0.starts(with: "\u{E9}") } },
            #Predicate { $0.stops.contains { $0.city.contains("st") } },
            #Predicate { $0.place.city.contains("ust") || $0.title.starts(with: "B") },
        ]
        #if canImport(Darwin)
        predicates += [
            #Predicate { $0.title.localizedStandardContains("") },
            #Predicate { $0.title.localizedStandardContains("E") },
            #Predicate { $0.title.localizedStandardContains("ZEB") },
        ]
        #endif
        return predicates + [
            #Predicate { $0.title == "A" },
            #Predicate { $0.title != "A" },
            #Predicate { $0.title < "b" },
            #Predicate { "b" <= $0.title },
            #Predicate { $0.title > "" },
            #Predicate { $0.title == "\u{E9}" },
            #Predicate { $0.title < "\u{E9}" },
            #Predicate { $0.subtitle == nil },
            #Predicate { $0.subtitle != nil },
            #Predicate { $0.rank < 0 },
            #Predicate { $0.rank >= 2 },
            #Predicate { 3 > $0.rank },
            #Predicate { $0.big > edge },
            #Predicate { $0.big == edge },
            #Predicate { $0.score <= 0.25 },
            #Predicate { $0.isPinned },
            #Predicate { !$0.isPinned },
            #Predicate { $0.isPinned == false },
            #Predicate { $0.priority == high },
            #Predicate { $0.priority != high },
            #Predicate { $0.due < cutoff },
            #Predicate { $0.due >= cutoff },
            #Predicate { $0.id == first },
            #Predicate { $0.place.city == "Austin" },
            #Predicate { $0.place.isOpen },
            #Predicate { ranks.contains($0.rank) },
            #Predicate { none.contains($0.rank) },
            #Predicate { titles.contains($0.title) },
            #Predicate { $0.labels.contains("\u{E9}") },
            #Predicate { !$0.labels.contains("A") },
            #Predicate { $0.labels.contains { $0 > "A" } },
            #Predicate { $0.stops.contains { $0.city == "Austin" && $0.isOpen } },
            #Predicate { !$0.stops.contains { $0.isOpen || !$0.isOpen } },
            #Predicate { $0.address?.city == "Austin" },
            #Predicate { $0.address?.city == "" },
            #Predicate { $0.address?.city != "Austin" },
            #Predicate { $0.address?.city == nil },
            #Predicate { $0.isPinned && ($0.rank > 0 || !($0.title == "A" && $0.place.isOpen)) },
            #Predicate { !($0.isArchived || $0.subtitle == nil) && $0.big >= edge },
        ]
    }()

    @Test func everyFilterSelectsWhatThePredicateAccepts() throws {
        let database = try LocalDatabase(for: [Item.self], file: nil)
        try database.transaction { $0.insert(Self.items) }
        for predicate in Self.predicates {
            let filter = try #require(JSONFilter(predicate))
            let found = Set(try database.rows(of: "Item", where: filter, in: Zone.default).map(\.id.value))
            let expected = Set(try Self.items.filter { try predicate.evaluate($0) }.map { JSONRepresentation(identifier: $0.id) })
            #expect(found == expected, "\(filter)")
        }
    }

    @Test func aStringMethodRunsAsSwiftRunsIt() throws {
        let database = try LocalDatabase(for: [Item.self], file: nil)
        try database.transaction { $0.insert(Self.items) }
        // Built by hand, since only Apple's Foundation translates the method from a predicate.
        for search in ["", "E", "\u{E9}", "zeb"] {
            let found = Set(try database.rows(of: "Item", where: .string(["title"], .localizedStandardContains, search), in: Zone.default).map(\.id.value))
            let expected = Set(Self.items.filter { $0.title.localizedStandardContains(search) }.map { JSONRepresentation(identifier: $0.id) })
            #expect(found == expected, "localizedStandardContains(\(search))")
        }
        let missing = try database.rows(of: "Item", where: .string(["rank"], .contains, "1"), in: Zone.default)
        #expect(missing.isEmpty, "A number is not text.")
    }

    private struct Pin: Codable, Identifiable {
        var id: String
        var title: String
        var rank: Int
        var isPinned: Bool
        var note: String?
    }

    @Test func aMissingKeyReadsAsFetchFillsIt() throws {
        let database = try LocalDatabase(for: [Pin.self], file: nil)
        try database.execute(#"INSERT INTO "values" (zone, owner, type, id, value) VALUES ('Default', '', 'Pin', '"p1"', ?)"#, [#"{"id":"p1"}"#])
        let pin = try #require(try database.fetch(Pin.self, id: "p1"), "An older version's value decodes with defaults.")
        let predicates: [Predicate<Pin>] = [
            #Predicate { $0.title == "" },
            #Predicate { $0.rank == 0 },
            #Predicate { $0.rank < 1 },
            #Predicate { !$0.isPinned },
            #Predicate { $0.isPinned == false },
            #Predicate { $0.note == nil },
            #Predicate { $0.note == "" },
        ]
        for predicate in predicates {
            let filter = try #require(JSONFilter(predicate))
            #expect(try database.rows(of: "Pin", where: filter, in: Zone.default).isEmpty != predicate.evaluate(pin), "\(filter)")
        }
    }

    @Test func aFilterWithNoSQLFormThrows() throws {
        let database = try LocalDatabase(for: [Pin.self], file: nil)
        #expect(throws: DatabaseError.self) {
            try database.rows(of: "Pin", where: .comparison(["a\"b"], .equal, .string("x")), in: Zone.default)
        }
    }
}

/// References read by either end, and the values they fill.
struct ReferenceReadTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder
    typealias Path = Relationship.Reference.Path

    func path(_ type: String, _ property: String?, _ id: JSONRepresentation) -> Path {
        Path(type: type, path: property, id: id)
    }

    /// A database holding note n1 added to tags 1 then 2, in folder f1, and pointing at note n2.
    func database() throws -> LocalDatabase {
        let database = try LocalDatabase(for: [Note.self, Tag.self, Folder.self], file: nil)
        try database.transaction { batch in
            batch.insert([Note(id: "n1"), Note(id: "n2")])
            batch.insert([Tag(id: 1), Tag(id: 2), Tag(id: 3)])
            batch.insert(Folder(id: "f1"))
            batch.insert([
                Relationship.Reference(source: path("Note", "tags", .string("n1")), target: path("Tag", "notes", .number("1"))),
                Relationship.Reference(source: path("Note", "tags", .string("n1")), target: path("Tag", "notes", .number("2"))),
                Relationship.Reference(source: path("Folder", "notes", .string("f1")), target: path("Note", "folder", .string("n1"))),
                Relationship.Reference(source: path("Note", "related", .string("n1")), target: path("Note", nil, .string("n2"))),
            ])
        }
        return database
    }

    @Test func aReferenceIsFoundByEitherSide() throws {
        let database = try database()
        let note = JSONRepresentation(identifier: path("Note", "tags", .string("n1")))
        #expect(try database.rows(of: "Reference", where: .comparison(["source"], .equal, note), in: Zone.default).count == 2)
        let tag = JSONRepresentation(identifier: path("Tag", "notes", .number("2")))
        let found = try database.rows(of: "Reference", where: .comparison(["target"], .equal, tag), in: Zone.default)
        #expect(found.count == 1)
        #expect(try database.rows(of: "Reference", where: .comparison(["target"], .equal, note), in: Zone.default).isEmpty)
    }

    @Test func aDeletedReferenceIsNotFound() throws {
        let database = try database()
        let reference = Relationship.Reference(source: path("Note", "tags", .string("n1")), target: path("Tag", "notes", .number("2")))
        try database.transaction { $0.delete(reference) }
        let note = JSONRepresentation(identifier: path("Note", "tags", .string("n1")))
        #expect(try database.rows(of: "Reference", where: .comparison(["source"], .equal, note), in: Zone.default).count == 1)
    }

    @Test func aKeyPathReadsEveryRelationshipWithoutTheHolder() throws {
        let database = try database()
        #expect(try database.fetch(\Note.$tags, of: "n1").map(\.id) == [1, 2], "In the order they were added.")
        #expect(try database.fetch(\Note.$folder, of: "n1")?.id == "f1", "From the other side's reference.")
        #expect(try database.fetch(\Note.$related, of: "n1").map(\.id) == ["n2"], "A one-sided reference.")
        #expect(try database.fetch(\Tag.$notes, of: 1).map(\.id) == ["n1"], "The answering side reads the same reference.")
        #expect(try database.fetch(\Tag.$notes, of: 3).isEmpty)
        #expect(try database.fetch(\Folder.$notes, of: "f1").map(\.id) == ["n1"])
        #expect(try database.fetch(\Note.$related, of: "n2").isEmpty, "A one-sided reference's target knows nothing of it.")
        #expect(try database.fetch(\Note.$tags, of: "n2").isEmpty)
        let note = try #require(try database.fetch(Note.self, id: "n1"))
        #expect(note.tags.isEmpty && note.folder == nil, "A fetched model holds no references, only where they are.")
    }

    @Test func aReferenceLookupUsesItsIndex() throws {
        let database = try database()
        try database.transaction { batch in
            for id in 10..<60 {
                batch.insert(Relationship.Reference(source: path("Note", "tags", .string("n\(id)")), target: path("Tag", "notes", .number("1"))))
            }
        }
        try database.execute("ANALYZE")
        #expect(try database.text(#"SELECT count(*) FROM "references" WHERE source_id LIKE '"n%'"#) == [["53"]], "Inserted as values, they are stored as references.")
        let plan = try database.text(
            #"EXPLAIN QUERY PLAN SELECT id FROM "references" WHERE zone = 'Default' AND owner = '' AND timestamp IS NOT NULL AND (source_type, source_id) IN (SELECT value ->> 0, value ->> 1 FROM json_each(?))"#,
            [#"[["Note","\"n1\""]]"#]
        ).map { $0.compactMap(\.self).joined(separator: " ") }.joined(separator: "\n")
        #expect(plan.contains("references_source"), "\(plan)")
    }
}

/// An edit made from a value it read, merged onto whatever was saved since.
struct EditMergeTests {
    struct Card: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        var body: String
    }

    func json(_ card: Card) throws -> JSONRepresentation {
        try JSONRepresentation(card)
    }

    /// Saves `ours`, edited from `base`, over what the database holds, and returns what it then holds.
    func save(_ ours: Card, from base: Card?, in database: LocalDatabase) throws -> Card? {
        try database.apply([.editing(LocalDatabase.Snapshot(ours, zone: Zone.default), base: try base.map(json))])
        return try database.fetch(Card.self, id: ours.id)
    }

    @Test func anEditOverAnUnchangedValueSavesAsIs() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        let base = Card(id: "c1", title: "A", body: "B")
        try database.transaction { $0.insert(base) }
        #expect(try save(Card(id: "c1", title: "O", body: "B"), from: base, in: database) == Card(id: "c1", title: "O", body: "B"))
    }

    @Test func aChangeSavedSinceToAnotherKeyIsKept() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        let base = Card(id: "c1", title: "A", body: "B")
        try database.transaction { $0.insert(Card(id: "c1", title: "A", body: "Theirs")) }
        #expect(try save(Card(id: "c1", title: "Ours", body: "B"), from: base, in: database) == Card(id: "c1", title: "Ours", body: "Theirs"))
    }

    @Test func oursWinsWhereBothChangedAKey() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        let base = Card(id: "c1", title: "A", body: "B")
        try database.transaction { $0.insert(Card(id: "c1", title: "Theirs", body: "B")) }
        #expect(try save(Card(id: "c1", title: "Ours", body: "B"), from: base, in: database) == Card(id: "c1", title: "Ours", body: "B"))
    }

    @Test func aNewValueOverOneSavedSinceKeepsOurs() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        try database.transaction { $0.insert(Card(id: "c1", title: "Theirs", body: "Theirs")) }
        #expect(try save(Card(id: "c1", title: "Ours", body: "Ours"), from: nil, in: database) == Card(id: "c1", title: "Ours", body: "Ours"))
    }

    @Test func aValueRemovedSinceIsSavedAsEdited() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        let base = Card(id: "c1", title: "A", body: "B")
        try database.transaction { $0.insert(base) }
        try database.transaction { $0.delete(base) }
        #expect(try save(Card(id: "c1", title: "Ours", body: "B"), from: base, in: database) == Card(id: "c1", title: "Ours", body: "B"))
    }
}

/// Public queries give exactly what Swift gives by decoding every value, then filtering, sorting and slicing.
struct QueryAgreementTests {
    /// Text under each comparator and in reverse, numbers, dates, an optional, two terms, and a computed property.
    private static let sorts: [[SortDescriptor<Item>]] = [
        [],
        [SortDescriptor(\.title)],
        [SortDescriptor(\.title, comparator: .lexical)],
        [SortDescriptor(\.title, comparator: .lexical, order: .reverse)],
        [SortDescriptor(\.rank, order: .reverse)],
        [SortDescriptor(\.score), SortDescriptor(\.title, comparator: .lexical)],
        [SortDescriptor(\.due)],
        [SortDescriptor(\.subtitle)],
        [SortDescriptor(\.big, order: .reverse)],
        [SortDescriptor(\.titleLength)],
    ]

    /// What only a predicate's own expressions say: `count` and `isEmpty`, `??`, optional chaining into a method, two
    /// properties compared, arithmetic, the ternary, `allSatisfy`, ranges, an element test reading the value holding
    /// the list, a constant list holding `nil`, and a whole struct compared by its JSON.
    private static let expressions: [Predicate<Item>] = {
        let subtitles: [String?] = [nil, "A"]
        let place = Item.Place(city: "Austin", isOpen: true)
        return [
            #Predicate { $0.title.isEmpty },
            #Predicate { !$0.labels.isEmpty },
            #Predicate { $0.labels.count >= 2 },
            #Predicate { $0.title.count == 1 },
            #Predicate { $0.stops.count == 0 },
            #Predicate { ($0.subtitle ?? "") == "" },
            #Predicate { ($0.subtitle ?? "A") < "B" },
            #Predicate { ($0.address?.city ?? "none") == "none" },
            #Predicate { $0.subtitle?.isEmpty == true },
            #Predicate { $0.subtitle?.contains("A") == true },
            #Predicate { $0.title == $0.place.city },
            #Predicate { $0.title != $0.place.city },
            #Predicate { $0.rank < $0.labels.count },
            #Predicate { $0.labels.count * 2 + 1 > 3 },
            #Predicate { $0.labels.count - $0.stops.count == 0 },
            #Predicate { $0.score * 2 > 0.5 },
            #Predicate { -$0.score < 0 },
            #Predicate { $0.rank / 2 == 1 },
            #Predicate { $0.rank % 3 == 0 },
            #Predicate { $0.isPinned ? $0.rank > 0 : $0.title == "A" },
            #Predicate { ($0.isPinned ? $0.title : $0.place.city) == "Austin" },
            #Predicate { $0.stops.allSatisfy { $0.isOpen } },
            #Predicate { $0.labels.allSatisfy { $0 != "A" } },
            #Predicate { (1...42).contains($0.rank) },
            #Predicate { (0..<2).contains($0.rank) },
            #Predicate { ("A"..."a").contains($0.title) },
            #Predicate { item in item.stops.contains { $0.city == item.title } },
            #Predicate { $0.labels.contains($0.title) },
            #Predicate { subtitles.contains($0.subtitle) },
            #Predicate { $0.title.contains($0.place.city) },
            #Predicate { $0.place == place },
            #Predicate { $0.address == place },
        ]
    }()

    @Test func everyQueryMatchesSwift() throws {
        let database = try LocalDatabase(for: [Item.self], file: nil)
        try database.transaction { $0.insert(FilterSQLTests.items) }
        let predicates: [Predicate<Item>?] = [nil] + FilterSQLTests.predicates + Self.expressions
        for predicate in predicates {
            let filtered: [Item] = try FilterSQLTests.items.filter { try predicate?.evaluate($0) ?? true }
            #expect(try database.count(Item.self, where: predicate) == filtered.count)
            for sort in Self.sorts {
                for (offset, limit) in [(0, nil), (2, 3)] as [(Int, Int?)] {
                    let expected: [UUID] = Array(filtered.sorted(using: sort).dropFirst(offset).prefix(limit ?? .max)).map(\.id)
                    let found: [UUID] = try database.fetch(Item.self, where: predicate, sortBy: sort, offset: offset, limit: limit).map(\.id)
                    #expect(found == expected, "\(predicate.map { String(describing: $0.expression) } ?? "all") sorted by \(sort.map(\.keyPath)) from \(offset)")
                }
            }
        }
    }

    @Test func whatSQLiteCannotRunThrowsNamingIt() throws {
        let database = try LocalDatabase(for: [Item.self], file: nil)
        try database.transaction { $0.insert(FilterSQLTests.items) }
        let computed = try #require(#expect(throws: DatabaseError.self) { try database.fetch(Item.self, where: #Predicate { $0.titleLength > 1 }) })
        guard case .unsupportedPredicate(let message) = computed else { Issue.record("\(computed)"); return }
        #expect(message == "A Predicate<Item> reads Int of Item, computed or recorded by its JSONDefaultable default, which SQLite cannot run.")
        let subscripted = try #require(#expect(throws: DatabaseError.self) { try database.count(Item.self, where: #Predicate { $0.labels[0] == "A" }) })
        #expect(subscripted.localizedDescription == "A Predicate<Item> uses CollectionIndexSubscript, which SQLite cannot run.")
    }

    @Test func aRelationshipPredicateReadsTheReferences() throws {
        typealias Note = ReferenceTests.Note
        typealias Tag = ReferenceTests.Tag
        let database = try ReferenceReadTests().database()
        let two = 2, three = 3, one = 1
        let first = "f1", other = "n2", note = "n1"
        // Note n1 holds tags 1 and 2, folder f1 and note n2. Note n2 holds nothing.
        let predicates: [(Predicate<Note>, [String])] = [
            (#Predicate { $0.$tags.contains { tag in tag.id == two } }, ["n1"]),
            (#Predicate { $0.$tags.contains { tag in tag.id == three } }, []),
            (#Predicate { !$0.$tags.contains { tag in tag.id == one } }, ["n2"]),
            (#Predicate { $0.$tags.contains { tag in tag.id != two } }, ["n1"]),
            (#Predicate { $0.$tags.contains { tag in tag.id > one } }, ["n1"]),
            (#Predicate { $0.$folder.id == first }, ["n1"]),
            (#Predicate { $0.$folder.id != first }, ["n2"]),
            (#Predicate { $0.$folder.id == nil }, ["n2"]),
            (#Predicate { $0.$folder.id != nil }, ["n1"]),
            (#Predicate { $0.$related.contains { note in note.id == other } }, ["n1"]),
            (#Predicate { $0.$tags.isEmpty }, ["n2"]),
            (#Predicate { !$0.$related.isEmpty }, ["n1"]),
            (#Predicate { $0.$tags.count >= 2 }, ["n1"]),
            (#Predicate { $0.$tags.count == $0.$related.count }, ["n2"]),
            (#Predicate { $0.$tags.allSatisfy { tag in tag.id > one } }, ["n2"]),
            (#Predicate { $0.$folder.id == first && $0.$tags.contains { tag in tag.id == two } }, ["n1"]),
        ]
        for (predicate, expected) in predicates {
            #expect(try database.fetch(Note.self, where: predicate).map(\.id) == expected, "\(predicate.expression)")
            #expect(try database.count(Note.self, where: predicate) == expected.count, "\(predicate.expression)")
        }
        let firstTag = #Predicate<Note> { $0.$tags.first?.id == two }
        #expect(throws: DatabaseError.self, "A relationship has no order SQL reads.") { try database.fetch(Note.self, where: firstTag) }
        let tagged = #Predicate<Tag> { $0.$notes.contains { $0.id == note } }
        #expect(try database.fetch(Tag.self, where: tagged).map(\.id) == [1, 2], "From the answering side.")
    }
}
