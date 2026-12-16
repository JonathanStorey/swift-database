import Foundation
@testable import SwiftDatabase
import Testing

/// Values JSON cannot hold, such as `Double.nan`, which the app can meet at any time, so they throw or are reported
/// rather than stop the app.
@MainActor
struct InvalidValueTests {
    /// A measurement whose value may be one JSON cannot hold.
    fileprivate struct Reading: Codable, Identifiable {
        var id: String
        var value: Double
    }

    /// A list holding readings through a one-sided reference.
    fileprivate struct Shelf: Codable, Identifiable {
        var id: String
        var value: Double = 0
        @References var readings: [Reading]

        init(id: String) { self.id = id }
    }

    private func database() throws -> LocalDatabase {
        try LocalDatabase(for: [Reading.self, Shelf.self], file: nil)
    }

    /// The message of `error` when it is `.invalidValue`, else `nil`.
    private func message(_ error: any Error) -> String? {
        if case .invalidValue(let message)? = error as? DatabaseError { return message }
        return nil
    }

    @Test func aTransactionWithAValueJSONCannotHoldThrowsAndSavesNothing() throws {
        let database = try database()
        var thrown: (any Error)?
        do {
            try database.transaction { batch in
                batch.insert(Reading(id: "fine", value: 1))
                batch.insert(Reading(id: "1", value: .nan))
            }
        } catch { thrown = error }
        let text: String? = thrown.flatMap(message)
        #expect(text?.contains("Reading") == true && text?.contains(".value") == true, "Named the value and its key: \(String(describing: text))")
        #expect(try database.fetch(Reading.self, id: "fine") == nil, "Nothing in the transaction was saved.")
    }

    @Test func aValueUnderAKeyJSONCannotHoldThrows() throws {
        let database = try database()
        var thrown: (any Error)?
        do { try database.transaction { $0.insert(Reading(id: "x", value: .infinity), forKey: "last") } } catch { thrown = error }
        #expect(thrown.flatMap(message) != nil)
        let context = LocalDatabase.Context(database)
        thrown = nil
        do { try context.insert(Reading(id: "x", value: .infinity), forKey: "last") } catch { thrown = error }
        #expect(thrown.flatMap(message) != nil)
    }

    @Test func aContextKeepsTheLastDraftAndReportsIt() throws {
        let context = LocalDatabase.Context(try database())
        var heard: [DatabaseError] = []
        context.errorHandlers.append((UUID(), { heard.append($0) }))
        context.insert(Reading(id: "1", value: 1))
        context.insert(Reading(id: "1", value: .nan))
        #expect(try context.fetch(Reading.self, id: "1")?.value == 1, "The last value that could be saved.")
        #expect(heard.count == 1 && heard.first.flatMap(message) != nil)
        try context.save()
        #expect(try context.database.fetch(Reading.self, id: "1")?.value == 1)
    }

    @Test func relatingAValueJSONCannotHoldThrowsAndChangesNothing() throws {
        let database = try database()
        let context = LocalDatabase.Context(database)
        let shelf = Shelf(id: "s")
        var thrown: (any Error)?
        do { try context.insert(Reading(id: "1", value: .nan), into: shelf.readings) } catch { thrown = error }
        #expect(thrown.flatMap(message) != nil)
        #expect(!context.hasChanges, "Neither the shelf nor the reference was drafted.")

        var source = Shelf(id: "t")
        source.value = .nan
        thrown = nil
        do { try database.transaction { try $0.insert(Reading(id: "2", value: 2), into: source.readings) } } catch { thrown = error }
        #expect(thrown.flatMap(message) != nil, "A source JSON cannot hold.")
        #expect(try database.fetch(Reading.self, id: "2") == nil)
    }

    @Test func anErrorCaughtBeforeAnyHandlerIsHeardByTheFirstOne() throws {
        let context = LocalDatabase.Context(try database())
        context.unreported = .invalidValue("The file could not open.")
        var heard: [DatabaseError] = []
        context.errorHandlers.append((UUID(), { heard.append($0) }))
        #expect(heard.count == 1)
        #expect(context.unreported == nil)
        context.errorHandlers.append((UUID(), { heard.append($0) }))
        #expect(heard.count == 1, "Heard once.")
    }

    @Test func theLastViewShownHearsAndOneDisappearingHandsBack() throws {
        let context = LocalDatabase.Context(try database())
        var heard: [String] = []
        let list = UUID(), detail = UUID()
        context.errorHandlers.append((list, { _ in heard.append("list") }))
        context.errorHandlers.append((detail, { _ in heard.append("detail") }))
        context.log(.invalidValue("x"), "testing")
        context.errorHandlers.removeAll { $0.view == detail }
        context.log(.invalidValue("x"), "testing")
        context.errorHandlers.append((detail, { _ in heard.append("detail") }))
        // The list disappears before the detail, as a navigation pop can order them.
        context.errorHandlers.removeAll { $0.view == list }
        context.log(.invalidValue("x"), "testing")
        #expect(heard == ["detail", "list", "detail"])
    }
}
