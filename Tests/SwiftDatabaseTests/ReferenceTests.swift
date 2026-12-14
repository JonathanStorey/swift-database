import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// How a property's address reads its targets' ids from reference rows: either end, newest last, unreadable left out.
/// Its models are the ones most tests share.
struct ReferenceTests {
    // The database pairs Note.tags with Tag.notes and Note.folder with Folder.notes. Note.related is a one-sided
    // reference.
    struct Folder: Codable, Identifiable {
        var id: String
        @References(deleteRule: .cascade) var notes: [Note]
        init(id: String) { self.id = id }
    }

    struct Tag: Codable, Identifiable {
        var id: Int
        @References(from: \Note.tags) var notes: [Note]
        init(id: Int) { self.id = id }
    }

    struct Note: Codable, Hashable, Identifiable {
        var id: String
        @Reference(from: \Folder.notes) var folder: Folder?
        @References var tags: [Tag]
        @References var related: [Note]
        init(id: String) { self.id = id }
    }

    let holder = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("n1"))

    /// A reference from the holder to the tag `id`, added at `timestamp`, to the tag's property `path`.
    func tag(_ id: Int, at timestamp: Timestamp = Timestamp(), path: String? = "notes") -> Relationship.Reference {
        let target = Relationship.Reference.Path(type: "Tag", path: path, id: .number(String(id)))
        return Relationship.Reference(source: holder, target: target, timestamp: timestamp)
    }

    /// The tags `references` hold for the holder, as a context reads them.
    func tags(_ references: [Relationship.Reference]) -> [Int] {
        Relationship.Address(source: holder).ids(of: Tag.self, in: references)
    }

    /// The timestamp `second` seconds past 1970.
    func second(_ second: Int) throws -> Timestamp {
        try Timestamp(Date(timeIntervalSince1970: TimeInterval(second)))
    }

    @Test func anAddressIsEqualByItsPlaceAlone() {
        #expect(Relationship.Address(source: holder) == Relationship.Address(source: holder))
        #expect(Relationship.Address(source: holder) != Relationship.Address(source: holder, zone: "Work"))
        #expect(Relationship.Address() != Relationship.Address(source: holder))
    }

    @Test func aReferenceReadsTheOtherEndFromEitherSide() throws {
        let folder = Relationship.Reference.Path(type: "Folder", path: "notes", id: .string("f1"))
        let note = Relationship.Reference.Path(type: "Note", path: "folder", id: .string("n1"))
        let reference = Relationship.Reference(source: folder, target: note)
        #expect(Relationship.Address(source: folder).ids(of: Note.self, in: [reference]) == ["n1"])
        #expect(Relationship.Address(source: note).ids(of: Note.self, in: [reference]) == ["f1"])
    }

    @Test func aSelfRelationshipPointsAtTheOtherNote() throws {
        let other = Relationship.Reference.Path(type: "Note", path: "related", id: .string("n2"))
        let mine = Relationship.Reference.Path(type: "Note", path: "related", id: .string("n1"))
        let address = Relationship.Address(source: mine)
        #expect(address.ids(of: Note.self, in: [Relationship.Reference(source: other, target: mine)]) == ["n2"])
        #expect(address.ids(of: Note.self, in: [Relationship.Reference(source: mine, target: other)]) == ["n2"], "Either end holds it.")
    }

    @Test func aReferenceThatCannotBeReadIsLeftOut() {
        let reference = Relationship.Reference(source: holder, target: Relationship.Reference.Path(type: "Tag", path: "notes", id: .string("not a number")))
        #expect(tags([reference, tag(7)]) == [7], "The target's id is not a Tag.ID.")
        let stranger = Relationship.Reference.Path(type: "Note", path: "tags", id: .string("n9"))
        #expect(Relationship.Address(source: stranger).ids(of: Tag.self, in: [tag(7)]).isEmpty, "The holder is at neither end.")
    }

    @Test func referencesSortInTheOrderTheyWereAdded() throws {
        #expect(tags([tag(3, at: try second(4)), tag(1, at: try second(2)), tag(2, at: try second(1)), tag(4, at: try second(3))]) == [2, 1, 4, 3])
    }

    @Test func referencesWithOneTimestampSortByTheTargetsID() {
        let timestamp = Timestamp()
        #expect(tags([tag(3, at: timestamp), tag(1, at: timestamp), tag(2, at: timestamp)]) == [1, 2, 3])
    }
}
