import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

private struct Folder: Codable, Identifiable {
    var id: String
}

private struct Project: Codable, Identifiable {
    var id: UUID
}

private struct Page: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    @Reference(to: Folder.self) var folderID: Folder.ID?
    @Reference(to: Folder.self, .nullify) var archiveID: Folder.ID?
    @Reference(to: Project.self, .deleteSelf) var projectID: Project.ID?
}

private struct Shelf: Codable {
    @Reference(to: Folder.self) var folderID: Folder.ID?
}

/// A reference inside a nested object, which no server can send as a reference.
private struct Library: Codable, Identifiable {
    var id: String
    var shelf: Shelf
}

struct ReferenceTests {
    let project = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00CF4FC964FF")!

    /// A page holding references, which only decoding can make.
    fileprivate func page() throws -> Page {
        let json = #"{"archiveID":"F2","folderID":"F1","id":"1","projectID":"\#(project.uuidString)","title":"T"}"#
        return try JSONDecoder().decode(Page.self, from: Data(json.utf8))
    }

    func text(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test func aValueBuiltInCodeHoldsNoReference() throws {
        let page = Page(id: "1", title: "T")
        #expect(page.folderID == nil)
        #expect(page.projectID == nil)
        #expect(page.$folderID == nil)
        #expect(try text(page) == #"{"id":"1","title":"T"}"#, "A nil reference is left out.")
    }

    @Test func itDecodesAndEncodesThePlainID() throws {
        let page = try page()
        #expect(page.folderID == "F1")
        #expect(page.archiveID == "F2")
        #expect(page.projectID == project)
        #expect(try text(page) == #"{"archiveID":"F2","folderID":"F1","id":"1","projectID":"\#(project.uuidString)","title":"T"}"#)
    }

    @Test func aValueNotFetchedHasNoAddress() throws {
        #expect(try page().$folderID == nil, "Only the database knows the zone.")
    }

    @Test func theSchemaNamesTheTargetAndTheAction() throws {
        let text = try JSONSchema(for: Page.self).description
        #expect(text.contains(#""folderID":{"type":"string","x-reference":"Folder"}"#))
        #expect(text.contains(#""archiveID":{"type":"string","x-reference":"Folder"}"#), "Nullify adds nothing.")
        #expect(text.contains(#""x-reference":"Project""#))
        #expect(text.contains(#""x-delete-self""#))
        #expect(text.contains(#""required":["id","title"]"#), "A reference is optional.")
    }

    @Test func equalityComparesTheIDAlone() throws {
        let database = try LocalDatabase(for: [Page.self], file: nil)
        let page = try page()
        try database.receive(page, type: "Page", id: "1", in: "Work")
        let fetched = try #require(try database.fetch(Page.self, id: "1", in: "Work"))
        #expect(fetched.$folderID != nil)
        #expect(page.$folderID == nil)
        #expect(fetched == page)
        #expect(fetched.hashValue == page.hashValue)
    }

    @Test func aFetchedReferenceKnowsItsAddress() throws {
        let database = try LocalDatabase(for: [Page.self], file: nil)
        try database.receive(page(), type: "Page", id: "1", in: "Work")
        try database.receive(page(), type: "Page", id: "1")
        let work = try #require(try database.fetch(Page.self, id: "1", in: "Work"))
        #expect(work.$folderID?.id == "F1")
        #expect(work.$folderID?.zone == "Work", "A reference points into the zone of the value holding it.")
        #expect(work.$projectID?.id == project)

        let home = try #require(try database.fetch(Page.self, id: "1"))
        #expect(home.$folderID?.zone == .null, "The default zone is stored as null.")
        #expect(home.$folderID != work.$folderID, "Two zones, two addresses.")
        #expect(home.$folderID == ReferenceID<Folder>(id: "F1", zone: .null))
    }

    @Test func everyActionSharesOneAddressType() {
        #expect(Reference<Project, DeleteSelf>.ID.self == ReferenceID<Project>.self)
        #expect(Reference<Project, Nullify>.ID.self == ReferenceID<Project>.self)
    }

    @Test func aNestedReferenceThrows() {
        #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Library.self], file: nil) }
    }
}
