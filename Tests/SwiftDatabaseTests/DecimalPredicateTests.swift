import Foundation
@testable import SwiftDatabase
import Testing

/// `Decimal` ordering runs in SQLite with `decimal_compare`, from each side's exact text, so a query agrees with Swift's
/// `<` even past the 15 digits a `Double` keeps. Found by Chinook Records' price increase, which was refused.
struct DecimalPredicateTests {
    struct Priced: Codable, Identifiable, Equatable {
        var id: Int
        var price: Decimal
        var discount: Decimal?
    }

    /// Two prices a `Double` cannot tell apart, beside ordinary ones.
    static let prices: [Priced] = [
        Priced(id: 1, price: Decimal(string: "0.99")!), Priced(id: 2, price: 1), Priced(id: 3, price: Decimal(string: "1.10")!, discount: 1),
        Priced(id: 4, price: Decimal(string: "0.10000000000000000001")!), Priced(id: 5, price: Decimal(string: "0.10000000000000000002")!),
    ]

    func database() throws -> LocalDatabase {
        let database = try LocalDatabase(for: Priced.self, file: nil)
        try database.transaction { $0.insert(Self.prices) }
        return database
    }

    @Test func comparisonsMatchSwift() throws {
        let database: LocalDatabase = try database()
        let big: Decimal = Decimal(string: "0.10000000000000000001")!
        let tenPercent: Decimal = Decimal(string: "1.1")!
        let predicates: [Predicate<Priced>] = [
            #Predicate { $0.price < 1 },
            #Predicate { $0.price <= 1 },
            #Predicate { 1 < $0.price },
            #Predicate { $0.price >= tenPercent },
            #Predicate { $0.price > big },
            #Predicate { $0.price < big && $0.price > 1 },
            #Predicate { ($0.discount ?? 0) < $0.price },
        ]
        for predicate in predicates {
            let fetched: [Int] = try database.fetch(Priced.self, where: predicate).map(\.id).sorted()
            let expected: [Int] = try Self.prices.filter(predicate.evaluate).map(\.id)
            #expect(fetched == expected)
        }
        #expect(try database.fetchCount(Priced.self, where: #Predicate { $0.price > big && $0.price < 1 }) == 2, "Past the 17 digits a Double keeps.")
    }

    @Test func aBatchUpdateSelectsByDecimal() throws {
        let database: LocalDatabase = try database()
        try database.transaction { batch in
            batch.update(Priced.self, where: #Predicate { $0.price > 0.5 && $0.price < 1 }) { $0.price *= Decimal(string: "1.1")! }
        }
        #expect(try database.fetchCount(Priced.self, where: #Predicate { $0.price > 0.5 && $0.price < 1 }) == 0)
        #expect(try database.fetch(Priced.self, where: #Predicate { $0.id == 1 }).first?.price == Decimal(string: "1.089"))
    }
}
