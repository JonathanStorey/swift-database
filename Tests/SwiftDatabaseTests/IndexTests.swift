import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// Versions of one type, named `Card` in each, so they share an index name.
enum IndexV1 { struct Card: Codable, Identifiable { var id: String; @Indexed var title: String } }
enum IndexV2 { struct Card: Codable, Identifiable { var id: String; var title: String } }
enum IndexV3 { struct Card: Codable, Identifiable { var id: String; @Indexed var title: Int } }

/// `@Indexed` properties and the index each makes, and reference predicates that the references' own indexes serve.
struct IndexTests {
    enum Priority: String, Codable, CaseIterable { case low, high }

    struct Place: Codable, Equatable {
        var city: String = ""
        @Indexed var code: Int = 0
    }

    struct Card: Codable, Identifiable {
        var id: String
        @Indexed var title: String = ""
        @Indexed var rank: Int = 0
        @Indexed var due: Date? = nil
        @Indexed var priority: Priority = .low
        @Indexed var isDone: Bool = false
        @Indexed var place: Place = Place()
        var note: String = ""
    }

    /// Two one-sided references to cards, whose targets are the same row end, `{"id":"\"c1\"","type":"Card"}`.
    struct Board: Codable, Identifiable {
        var id: Int
        @References var pinned: [Card]
        @References var archived: [Card]
    }

    struct Step: Codable { @Indexed var name: String = "" }
    struct Listed: Codable, Identifiable { var id: Int; @Indexed var labels: [String] = [] }
    struct Nested: Codable, Identifiable { var id: Int; var steps: [Step] = [] }

    /// The plan SQLite makes for a fetch of `T` in the default zone, written as `fetch(_:where:sortBy:limit:)` writes
    /// it, one line for each step.
    func plan<T: Codable & Identifiable>(_ database: LocalDatabase, _ predicate: Predicate<T>?, sortBy: [SortDescriptor<T>] = []) throws -> [String]
        where T.ID: Codable & Sendable {
        let name: String = String(describing: T.self)
        var arguments: [(any Sendable)?] = []
        let condition: String = try database.condition(of: name, where: predicate, in: Zone.default, arguments: &arguments)
        let idOrder: String = database.schemas[name]?.sortsIDByValue == true ? "id ->> '$', id" : "id"
        let order: [String] = sortBy.compactMap { $0.sql(on: #""values".value"#, schema: database.schemas[name]) } + [idOrder]
        let sql: String = #"EXPLAIN QUERY PLAN SELECT zone, owner, type, id, value FROM "values" WHERE \#(condition) ORDER BY \#(order.joined(separator: ", ")) LIMIT 50"#
        return try database.text(sql, arguments).map { $0.last.flatMap(\.self) ?? "" }
    }

    /// The value of `type` whose id is `id`, holding no references.
    func make<T: Decodable>(_ type: T.Type, _ id: Int) throws -> T {
        try JSONDecoder().decode(type, from: Data(#"{"id":\#(id)}"#.utf8))
    }

    /// The names of the indexes the database made for `@Indexed` properties, leaving out those in a localized order,
    /// which only Apple platforms make.
    func indexNames(_ database: LocalDatabase) throws -> [String] {
        try database.text(#"SELECT name FROM sqlite_schema WHERE type = 'index' AND tbl_name = 'values' AND name NOT LIKE 'values\_%' ESCAPE '\' AND name NOT LIKE '% localizedStandard %' ORDER BY name"#)
            .compactMap { $0[0] }
    }

    @Test func eachIndexedPropertyHasAnIndexByZone() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        #expect(try indexNames(database) == ["Card.due", "Card.isDone", "Card.place", "Card.place.code", "Card.priority", "Card.rank", "Card.title"])
        let sql = try database.text(#"SELECT name, sql FROM sqlite_schema WHERE name IN ('Card.title', 'Card.place', 'Card.due')"#)
        #expect(Dictionary(uniqueKeysWithValues: sql.map { ($0[0]!, $0[1]!) }) == [
            "Card.title": #"CREATE INDEX "Card.title" ON "values" (zone, owner, COALESCE(value ->> '$.title', '') COLLATE SWIFT, id) WHERE type = 'Card' AND value IS NOT NULL"#,
            "Card.place": #"CREATE INDEX "Card.place" ON "values" (zone, owner, value ->> '$.place', id) WHERE type = 'Card' AND value IS NOT NULL"#,
            "Card.due": #"CREATE INDEX "Card.due" ON "values" (zone, owner, value ->> '$.due', id) WHERE type = 'Card' AND value IS NOT NULL"#,
        ])
        #if canImport(Darwin)
        let localized = try database.text(#"SELECT name FROM sqlite_schema WHERE name LIKE 'Card.title localizedStandard %'"#)
        #expect(localized.count == 1)
        #endif
    }

    @Test func aFilterOrSortByAnIndexedPropertyUsesItsIndex() throws {
        let database = try LocalDatabase(for: [Card.self], file: nil)
        try database.transaction { batch in
            for i in 0..<600 {
                batch.insert(Card(id: "\(i)", title: "t\(i % 37)", rank: i % 11, priority: i % 2 == 0 ? .low : .high, isDone: i % 3 == 0, place: Place(city: "c\(i % 5)", code: i % 7)))
            }
        }
        // No ANALYZE here: a transaction writing 500 rows or more refreshes the statistics, without which SQLite read
        // the type's primary key range rather than an index.
        #expect(try database.text("SELECT count(*) FROM sqlite_stat1 WHERE idx = 'Card.title'") == [["1"]])
        let high = Priority.high, paris = Place(city: "Paris", code: 75)
        let filters: [(Predicate<Card>, String)] = [
            (#Predicate { $0.title == "t3" }, "Card.title (zone=? AND owner=? AND <expr>=?"),
            (#Predicate { $0.rank == 3 && $0.title != "x" }, "Card.rank (zone=? AND owner=? AND <expr>=?"),
            (#Predicate { (2...4).contains($0.rank) }, "Card.rank (zone=? AND owner=? AND <expr>>? AND <expr><?"),
            (#Predicate { $0.priority == high }, "Card.priority (zone=? AND owner=? AND <expr>=?"),
            (#Predicate { $0.isDone }, "Card.isDone (zone=? AND owner=? AND <expr>=?"),
            (#Predicate { $0.place.code == 7 }, "Card.place.code (zone=? AND owner=? AND <expr>=?"),
            (#Predicate { $0.place == paris }, "Card.place (zone=? AND owner=? AND <expr>=?"),
        ]
        for (predicate, index) in filters {
            let steps: [String] = try plan(database, predicate)
            #expect(steps.first?.hasPrefix("SEARCH values USING INDEX \(index)") == true, "\(predicate.expression): \(steps)")
        }
        // Read in the index's order, so a batch stops at its end with nothing left to sort.
        #expect(try plan(database, nil, sortBy: [SortDescriptor(\Card.rank)]) == ["SEARCH values USING INDEX Card.rank (zone=? AND owner=?)"])
        #if canImport(Darwin)
        let titles = try plan(database, nil, sortBy: [SortDescriptor(\Card.title)])
        #expect(titles.count == 1 && titles[0].hasPrefix("SEARCH values USING INDEX Card.title localizedStandard "), "\(titles)")
        #endif
        // What SQLite selects with the index is what Swift selects without it.
        let found = try database.fetch(Card.self, where: #Predicate { $0.rank > 8 && $0.title == "t9" && !$0.isDone }).map(\.id)
        #expect(found == ["416", "527"])
        #expect(try database.fetch(Card.self, where: #Predicate { $0.place == paris }).isEmpty)
        try database.transaction { $0.insert(Card(id: "p", place: paris)) }
        #expect(try database.fetch(Card.self, where: #Predicate { $0.place == paris }).map(\.id) == ["p"])
    }

    struct Numbered: Codable, Identifiable { var id: Int }
    struct Dated: Codable, Identifiable { var id: Date }
    struct Priced: Codable, Identifiable { var id: String; var price: Decimal; var code: UUID }

    @Test func numberIDsComeInValueOrderReadThroughTheirIndex() throws {
        let database = try LocalDatabase(for: [Numbered.self, Dated.self], file: nil)
        let ids: [Int] = [1, 10, 100, 2, 9, -3]
        try database.transaction { batch in for id in ids { batch.insert(Numbered(id: id)) } }
        #expect(try database.fetch(Numbered.self).map(\.id) == [-3, 1, 2, 9, 10, 100], "Not 1, 10, 100, 2, as text sorts them.")
        #expect(try database.fetch(Numbered.self, offset: 2, limit: 3).map(\.id) == [2, 9, 10])
        #expect(try plan(database, Predicate<Numbered>?.none) == ["SEARCH values USING INDEX Numbered id (zone=? AND owner=?)"])
        let dates: [Date] = [Date(timeIntervalSinceReferenceDate: 100), Date(timeIntervalSinceReferenceDate: 9), Date(timeIntervalSinceReferenceDate: -1)]
        try database.transaction { batch in for date in dates { batch.insert(Dated(id: date)) } }
        #expect(try database.fetch(Dated.self).map(\.id) == dates.sorted())
        #expect(try indexNames(database).contains("Dated id"))
    }

    @Test func uuidAndDecimalSortInSQLAsSwiftSortsThem() throws {
        let database = try LocalDatabase(for: [Priced.self], file: nil)
        let prices: [Decimal] = ["0.30000000000000000001", "0.3", "-2", "10", "0.29999999999999999999"].map { Decimal(string: $0)! }
        let values: [Priced] = prices.enumerated().map { Priced(id: "\($0.offset)", price: $0.element, code: UUID()) }
        try database.transaction { $0.insert(values) }
        let byPrice = SortDescriptor(\Priced.price), byCode = SortDescriptor(\Priced.code, order: .reverse)
        #expect(byPrice.sql(on: "value", schema: database.schemas["Priced"]) != nil, "Sorted by SQLite, not Swift.")
        #expect(byCode.sql(on: "value", schema: database.schemas["Priced"]) != nil)
        #expect(try database.fetch(Priced.self, sortBy: [byPrice], limit: 5).map(\.price) == prices.sorted())
        #expect(try database.fetch(Priced.self, sortBy: [byCode]).map(\.id) == values.sorted(using: byCode).map(\.id))
    }

    @Test func aTestForOneReferencedIDReadsEveryHolderOnceFromTheOtherEnd() throws {
        typealias Note = ReferenceTests.Note
        let database = try ReferenceReadTests().database()
        let two = 2, folder = "f1"
        let tagged = try plan(database, #Predicate<Note> { $0.tags.contains { $0.id == two } })
        #expect(tagged.contains("LIST SUBQUERY 1") && tagged.contains("SEARCH l USING INDEX references_target (zone=? AND owner=? AND target_type=? AND target_id=?)"), "\(tagged)")
        #expect(!tagged.contains { $0.hasPrefix("CORRELATED") }, "\(tagged)")
        let filed = try plan(database, #Predicate<Note> { $0.folder?.id == folder })
        #expect(filed.contains("SEARCH l USING INDEX references_source (zone=? AND owner=? AND source_type=? AND source_id=?)"), "\(filed)")
        // Any other test of the references reads each value's own, at the end it holds.
        let counted = try plan(database, #Predicate<Note> { $0.tags.count > 1 })
        #expect(counted.contains("SEARCH l USING INDEX references_source (zone=? AND owner=? AND source_type=? AND source_id=?)"), "\(counted)")
    }

    @Test func aReferenceInAnotherZoneIsNotHeld() throws {
        typealias Note = ReferenceTests.Note
        typealias Tag = ReferenceTests.Tag
        let database = try LocalDatabase(for: [Note.self, Tag.self, ReferenceTests.Folder.self], file: nil)
        try database.transaction { batch in
            try batch.insert(Tag(id: 2), into: Note(id: "n1").tags)
            batch.insert(Note(id: "n1"), in: "Work")
            batch.insert(Tag(id: 2), in: "Work")
        }
        let two = 2
        let predicates: [Predicate<Note>] = [
            #Predicate { $0.tags.contains { $0.id == two } },
            #Predicate { $0.tags.contains { $0.id > 1 } },
            #Predicate { !$0.tags.isEmpty },
            #Predicate { $0.tags.count == 1 },
        ]
        for predicate in predicates {
            #expect(try database.fetch(Note.self, where: predicate).map(\.id) == ["n1"], "\(predicate.expression)")
            #expect(try database.fetch(Note.self, where: predicate, in: "Work").isEmpty, "\(predicate.expression)")
        }
    }

    @Test func aPropertyThatIsItsOwnOtherSideHoldsAtEitherEnd() throws {
        typealias Contact = RelationshipTests.Contact
        let database = try LocalDatabase(for: [Contact.self], file: nil)
        let first = try make(Contact.self, 1), second = try make(Contact.self, 2), third = try make(Contact.self, 3)
        try database.transaction { batch in
            try batch.insert(second, into: first.friends)
            try batch.insert(second, into: third.friends)
            try batch.insert(third, into: first.colleagues)
        }
        let one = 1, two = 2, three = 3
        // 1 and 3 are friends of 2, and 1 and 3 are colleagues.
        let predicates: [(Predicate<Contact>, [Int])] = [
            (#Predicate { $0.friends.contains { $0.id == two } }, [1, 3]),
            (#Predicate { $0.friends.contains { $0.id == one } }, [2]),
            (#Predicate { $0.colleagues.contains { $0.id == three } }, [1]),
            (#Predicate { !$0.friends.contains { $0.id == three } }, [1, 3]),
        ]
        for (predicate, expected) in predicates {
            #expect(try database.fetch(Contact.self, where: predicate).map(\.id) == expected, "\(predicate.expression)")
        }
    }

    @Test func aOneSidedReferenceIsHeldOnlyThroughItsOwnProperty() throws {
        let database = try LocalDatabase(for: [Card.self, Board.self], file: nil)
        let first = try make(Board.self, 1), second = try make(Board.self, 2)
        try database.transaction { batch in
            try batch.insert(Card(id: "c1"), into: first.pinned)
            try batch.insert(Card(id: "c1"), into: second.archived)
        }
        let card = "c1"
        #expect(try database.fetch(Board.self, where: #Predicate { $0.pinned.contains { $0.id == card } }).map(\.id) == [1])
        #expect(try database.fetch(Board.self, where: #Predicate { $0.archived.contains { $0.id == card } }).map(\.id) == [2])
    }

    @Test func anIndexNoLongerAskedForGoesAndAChangedOneIsMadeAgain() throws {
        let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Database.sqlite")
        _ = try LocalDatabase(for: [IndexV1.Card.self], file: file)
        // An index an older version made.
        let older = try LocalDatabase(for: [IndexV2.Card.self], file: file)
        try older.execute(#"CREATE INDEX "Card.old" ON "values" (zone, value ->> '$.old') WHERE type = 'Card'"#)
        #expect(try indexNames(older) == ["Card.old"])
        let reopened = try LocalDatabase(for: [IndexV2.Card.self], file: file)
        #expect(try indexNames(reopened).isEmpty)
        let renumbered = try LocalDatabase(for: [IndexV3.Card.self], file: file)
        #expect(try renumbered.text(#"SELECT sql FROM sqlite_schema WHERE name = 'Card.title'"#)
            == [[#"CREATE INDEX "Card.title" ON "values" (zone, owner, COALESCE(value ->> '$.title', 0), id) WHERE type = 'Card' AND value IS NOT NULL"#]])
        _ = try LocalDatabase(for: [IndexV1.Card.self], file: file)
        let back = try LocalDatabase(for: [IndexV1.Card.self], file: file)
        #expect(try back.text(#"SELECT sql FROM sqlite_schema WHERE name = 'Card.title'"#)
            == [[#"CREATE INDEX "Card.title" ON "values" (zone, owner, COALESCE(value ->> '$.title', '') COLLATE SWIFT, id) WHERE type = 'Card' AND value IS NOT NULL"#]])
        #expect(try back.text(#"SELECT name FROM sqlite_schema WHERE type = 'index' AND name LIKE 'values\_%' ESCAPE '\' ORDER BY name"#)
            == [["values_pending"]])
    }

    @Test func aListADictionaryOrAPropertyInsideOneCannotBeIndexed() {
        let listed = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Listed.self], file: nil) }
        #expect(listed?.schemaMessage == "@Indexed Listed.labels holds a list or a dictionary, which no index can serve. Index a String, a number, a Bool, a Date, a UUID, an enum or a struct.")
        let nested = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Nested.self], file: nil) }
        #expect(nested?.schemaMessage == "Nested has an @Indexed inside a list or a dictionary, which no index can reach.")
    }
}
