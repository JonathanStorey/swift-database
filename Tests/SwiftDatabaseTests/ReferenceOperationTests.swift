import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

private struct Folder: Codable, Identifiable {
    var id: String
}

private struct Memo: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var subtitle: String?
    @Reference(to: Folder.self) var folderID: Folder.ID?
    @Reference(to: Folder.self, .deleteSelf) var archiveID: Folder.ID?
}

/// A transaction's `insert(_:into:at:)` and `remove(_:from:at:)`, the only ways the app sets or clears a reference.
struct ReferenceOperationTests {
    fileprivate let work = Folder(id: "F1")
    fileprivate let home = Folder(id: "F2")

    func open() throws -> LocalDatabase {
        let database = try LocalDatabase(for: [Folder.self, Memo.self], file: nil)
        try database.transaction { $0.insert(work) }
        try database.transaction { $0.insert(home) }
        return database
    }

    fileprivate func stored(in database: LocalDatabase) throws -> Memo {
        try #require(try database.fetch(Memo.self, id: "m1"))
    }

    @Test func savingToATargetSetsTheReference() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.folderID) }
        let memo = try stored(in: database)
        #expect(memo.folderID == "F1")
        #expect(memo.archiveID == nil, "Only the key path's reference is set.")
        #expect(memo.title == "T", "The rest of the value is saved too.")
    }

    @Test func twoReferencesToOneTypeAreToldApart() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: home, at: \.archiveID) }
        let memo = try stored(in: database)
        #expect(memo.archiveID == "F2")
        #expect(memo.folderID == nil)
    }

    @Test func aPlainSaveKeepsTheReference() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.folderID) }
        try database.transaction { $0.insert(Memo(id: "m1", title: "Edited")) }
        let memo = try stored(in: database)
        #expect(memo.folderID == "F1")
        #expect(memo.title == "Edited")
    }

    @Test func savingToAnotherTargetReplacesTheReference() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.folderID) }
        try database.transaction { try $0.insert(stored(in: database), into: home, at: \.folderID) }
        #expect(try stored(in: database).folderID == "F2")
    }

    @Test func aTargetNotStoredThrowsAndSavesNothing() throws {
        let database = try open()
        #expect(throws: DatabaseError.self) {
            try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: Folder(id: "missing"), at: \.folderID) }
        }
        #expect(try database.fetch(Memo.self, id: "m1") == nil)
    }

    @Test func aTargetInAnotherZoneThrows() throws {
        let database = try open()
        #expect(throws: DatabaseError.self) {
            try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.folderID, in: "Work") }
        }
    }

    @Test func aKeyPathThatIsNotAReferenceThrows() throws {
        let database = try open()
        #expect(throws: DatabaseError.self) {
            try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.subtitle) }
        }
    }

    @Test func removingFromTheTargetClearsTheReference() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.folderID) }
        try database.transaction { try $0.remove(Memo(id: "m1", title: "Ignored"), from: work, at: \.folderID) }
        let memo = try stored(in: database)
        #expect(memo.folderID == nil)
        #expect(memo.title == "T", "Only the reference changes.")
    }

    @Test func removingFromAnotherTargetDoesNothing() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.folderID) }
        try database.transaction { try $0.remove(stored(in: database), from: home, at: \.folderID) }
        #expect(try stored(in: database).folderID == "F1")
    }

    @Test func aReferenceTheAppSetKeepsItsAction() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: home, at: \.archiveID) }
        try database.transaction { $0.delete(home) }
        #expect(try database.fetch(Memo.self, id: "m1") == nil, "Removing the target removes a .deleteSelf holder.")
    }

    @Test func aNewTargetAndItsReferenceSaveTogetherInATransaction() throws {
        let database = try open()
        let travel = Folder(id: "F3")
        try database.transaction { batch in
            batch.insert(travel)
            try batch.insert(Memo(id: "m1", title: "T"), into: travel, at: \.folderID)
        }
        #expect(try stored(in: database).folderID == "F3")
    }

    @Test func aMissingTargetSavesNothingInTheTransaction() throws {
        let database = try open()
        #expect(throws: DatabaseError.self) {
            try database.transaction { batch in
                batch.insert(Memo(id: "m2", title: "Other"))
                try batch.insert(Memo(id: "m1", title: "T"), into: Folder(id: "missing"), at: \.folderID)
            }
        }
        #expect(try database.fetch(Memo.self, id: "m2") == nil)
    }

    @Test func aTransactionCanRemoveAReference() throws {
        let database = try open()
        try database.transaction { try $0.insert(Memo(id: "m1", title: "T"), into: work, at: \.folderID) }
        try database.transaction { batch in
            try batch.remove(Memo(id: "m1", title: "T"), from: work, at: \.folderID)
        }
        #expect(try stored(in: database).folderID == nil)
    }
}
