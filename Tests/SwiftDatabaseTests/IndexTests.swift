import Foundation
@testable import SwiftDatabase
import Testing

/// Indexes an `Indexed` type names: built, kept and dropped as the database opens, and chosen by SQLite for the
/// queries they serve.
struct IndexTests {
    struct Chore: Codable, Equatable, Identifiable, Indexed {
        var id: Int
        var title: String
        var isDone: Bool
        var priority: Int
        var due: Date
        var note: String?

        static var indexes: [[PartialKeyPath<Chore>]] { [[\.due], [\.isDone, \.priority], [\.title]] }
    }

    /// The same type, as a version that names no index.
    enum Plain {
        struct Chore: Codable, Identifiable {
            var id: Int
            var title: String
        }
    }

    /// The same type, as a version that names one index, another way.
    enum Changed {
        struct Chore: Codable, Identifiable, Indexed {
            var id: Int
            var title: String
            var priority: Int
            var due: Date

            static var indexes: [[PartialKeyPath<Chore>]] { [[\.due], [\.priority, \.due]] }
        }
    }

    struct Computed: Codable, Identifiable, Indexed {
        var id: Int
        var title: String
        var shout: String { title.uppercased() }

        static var indexes: [[PartialKeyPath<Computed>]] { [[\.shout]] }
    }

    func chore(_ id: Int) -> Chore {
        Chore(id: id, title: "Chore \(id % 7)", isDone: id % 3 == 0, priority: id % 5, due: Date(timeIntervalSinceReferenceDate: Double(id * 37 % 101)))
    }

    /// A temporary file, removed with its folder by the caller.
    func file() -> URL {
        URL.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "Index.sqlite")
    }

    /// Each index the types named, by name, with the SQL that made it and the page it starts at, which changes when it
    /// is built again.
    func indexes(in database: LocalDatabase) throws -> [String: [String?]] {
        let rows = try database.text(#"SELECT name, sql, rootpage FROM sqlite_master WHERE type = 'index' AND instr(name, '(') > 0"#)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0] ?? "", Array($0.dropFirst())) })
    }

    /// SQLite's plan for the query `fetch` runs for `predicate` and `sortBy`, at most 20 values, one step a line.
    func plan(_ database: LocalDatabase, where predicate: Predicate<Chore>? = nil, sortBy: [SortDescriptor<Chore>] = [], in zone: String? = nil) throws -> String {
        var arguments: [(any Sendable)?] = []
        let condition: String = try database.condition(of: "Chore", where: predicate, excluding: [], in: zone, arguments: &arguments)
        let order: [String] = sortBy.compactMap { $0.sql(on: #""values".value"#, schema: database.schemas["Chore"]) } + ["id"]
        let rows = try database.execute(#"EXPLAIN QUERY PLAN SELECT id, value FROM "values" WHERE \#(condition) ORDER BY \#(order.joined(separator: ", ")) LIMIT 20"#, arguments)
        return rows.compactMap { $0.last as? String }.joined(separator: "\n")
    }

    @Test func eachIndexIsBuiltAsTheDatabaseOpens() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        let built = try indexes(in: database)
        #expect(Set(built.keys) == ["Chore($.due)", "Chore($.isDone, $.priority)", "Chore($.title)"])
        #expect(built["Chore($.isDone, $.priority)"]?.first == #"CREATE INDEX "Chore($.isDone, $.priority)" ON "values" (id ->> '$.type', id -> '$.zone', COALESCE(value ->> '$.isDone', 0), COALESCE(value ->> '$.priority', 0)) WHERE id ->> '$.type' = 'Chore'"#)
    }

    @Test func anIndexIsKeptRebuiltOrDroppedAsTheTypesSay() throws {
        let file = file()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = try indexes(in: LocalDatabase(for: [Chore.self], file: file))
        #expect(try indexes(in: LocalDatabase(for: [Chore.self], file: file)) == first, "Opened again, nothing is built again.")
        let changed = try indexes(in: LocalDatabase(for: [Changed.Chore.self], file: file))
        #expect(Set(changed.keys) == ["Chore($.due)", "Chore($.priority, $.due)"])
        #expect(changed["Chore($.due)"] == first["Chore($.due)"], "An index named the same way stays.")
        #expect(try indexes(in: LocalDatabase(for: [Plain.Chore.self], file: file)).isEmpty, "An index no type names goes.")
        #expect(try LocalDatabase(for: [Plain.Chore.self], file: file).text(#"SELECT count(*) FROM sqlite_master WHERE name = 'values_type'"#) == [["1"]])
    }

    @Test func aPropertyThatIsNotStoredCannotBeIndexed() throws {
        #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Computed.self], file: nil) }
    }

    @Test func anIndexServesASortAndStopsAtTheLimit() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        for sortBy in [[SortDescriptor(\Chore.due)], [SortDescriptor(\Chore.due, order: .reverse)]] {
            let plan: String = try plan(database, sortBy: sortBy)
            #expect(plan.contains("Chore($.due)"), "\(plan)")
            // In reverse, values that sort the same still come in id order, so only they are sorted.
            #expect(!plan.contains("TEMP B-TREE FOR ORDER BY"), "Read in order, never sorted whole: \(plan)")
        }
        let shared: String = try plan(database, sortBy: [SortDescriptor(\.due)], in: "work")
        #expect(shared.contains("Chore($.due)") && !shared.contains("TEMP B-TREE"), "In any zone: \(shared)")
    }

    @Test func anIndexServesEqualityThenSort() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        let predicates: [Predicate<Chore>] = [#Predicate { !$0.isDone }, #Predicate { $0.isDone }, #Predicate { $0.isDone == false }]
        for predicate in predicates {
            let plan: String = try plan(database, where: predicate, sortBy: [SortDescriptor(\.priority)])
            #expect(plan.contains("Chore($.isDone, $.priority)") && !plan.contains("TEMP B-TREE"), "\(plan)")
        }
        let both: String = try plan(database, where: #Predicate { !$0.isDone && $0.priority == 2 })
        #expect(both.contains("Chore($.isDone, $.priority)"), "\(both)")
    }

    @Test func anIndexServesAComparisonAndARange() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        let start = Date(timeIntervalSinceReferenceDate: 10), end = Date(timeIntervalSinceReferenceDate: 20)
        let predicates: [Predicate<Chore>] = [#Predicate { $0.due > start }, #Predicate { (start...end).contains($0.due) }, #Predicate { $0.due >= start && $0.due < end }]
        for predicate in predicates {
            let plan: String = try plan(database, where: predicate, sortBy: [SortDescriptor(\.due)])
            #expect(plan.contains("SEARCH") && plan.contains("Chore($.due)"), "Searched, not scanned: \(plan)")
            #expect(!plan.contains("TEMP B-TREE"), "\(plan)")
        }
    }

    @Test func aQueryAnswersAsSwiftDoesWithItsIndexes() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        let chores: [Chore] = (1...60).map(chore)
        try database.transaction { batch in for chore in chores { batch.insert(chore) } }
        let middle = Date(timeIntervalSinceReferenceDate: 50)
        let cases: [(Predicate<Chore>?, [SortDescriptor<Chore>])] = [
            (nil, [SortDescriptor(\.due)]),
            (#Predicate { !$0.isDone }, [SortDescriptor(\.priority, order: .reverse)]),
            (#Predicate { $0.isDone && $0.priority > 1 }, [SortDescriptor(\.priority), SortDescriptor(\.due)]),
            (#Predicate { !($0.priority > 2) }, [SortDescriptor(\.due)]),
            (#Predicate { $0.due < middle || $0.priority == 4 }, [SortDescriptor(\.due, order: .reverse)]),
            (#Predicate { (1...3).contains($0.priority) && !$0.isDone }, [SortDescriptor(\.due)]),
        ]
        for (predicate, sortBy) in cases {
            // Values that sort the same keep the order of their ids, as the database stores them.
            let expected: [Chore] = try chores.filter { try predicate?.evaluate($0) ?? true }
                .sorted { LocalDatabase.Snapshot.ID(type: "Chore", id: $0.id, zone: nil).text < LocalDatabase.Snapshot.ID(type: "Chore", id: $1.id, zone: nil).text }
                .sorted(using: sortBy)
            #expect(try database.fetch(Chore.self, where: predicate, sortBy: sortBy) == expected)
            #expect(try database.fetch(Chore.self, where: predicate, sortBy: sortBy, offset: 3, limit: 5) == Array(expected.dropFirst(3).prefix(5)))
            #expect(try database.count(Chore.self, where: predicate) == expected.count)
        }
    }

    @Test func aMissingBoolReadsAsFalseThroughItsIndex() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        // Written by a version before `isDone`, which `fetch` fills as `false`.
        let older = LocalDatabase.Snapshot(id: LocalDatabase.Snapshot.ID(type: "Chore", id: 1, zone: nil), json: Data(#"{"id":1,"title":"Old","priority":0,"due":0}"#.utf8), tag: nil)
        try database.save(server: [older])
        #expect(try database.fetch(Chore.self, where: #Predicate { !$0.isDone }).map(\.id) == [1])
        #expect(try database.fetch(Chore.self, where: #Predicate { $0.isDone }).isEmpty)
    }

    @Test func textIsReindexedWhenTheSystemOrLanguageChanges() throws {
        let file = file()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let database = try LocalDatabase(for: [Chore.self], file: file)
        let stamp: [[String?]] = try database.text("SELECT stamp FROM collation")
        #expect(stamp.count == 1 && stamp.first?.first??.contains(Locale.current.identifier) == true)
        try database.execute("UPDATE collation SET stamp = 'an older system'")
        #expect(try LocalDatabase(for: [Chore.self], file: file).text("SELECT stamp FROM collation") == stamp, "Rebuilt, then stamped again.")
    }

    #if canImport(Darwin)
    @Test func textIsKeptInTheOrderASortDescriptorSortsIt() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        let plan: String = try plan(database, sortBy: [SortDescriptor(\.title)])
        #expect(plan.contains("Chore($.title)") && !plan.contains("TEMP B-TREE"), "\(plan)")
    }
    #else
    @Test func withoutLocalizedSortsTextIsKeptInStringsOrder() throws {
        let database = try LocalDatabase(for: [Chore.self], file: nil)
        let plan: String = try plan(database, where: #Predicate { $0.title == "Chore 1" })
        #expect(plan.contains("Chore($.title)"), "\(plan)")
    }
    #endif
}
