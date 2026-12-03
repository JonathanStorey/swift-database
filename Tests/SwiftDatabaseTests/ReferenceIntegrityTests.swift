import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

private struct Bin: Codable, Identifiable {
    var id: String
}

/// Cleared when its bin is removed.
private struct Widget: Codable, Identifiable {
    var id: String
    var name: String
    @Reference(to: Bin.self) var binID: Bin.ID?
}

/// Shared with its bin in CloudKit, and otherwise cleared like nullify.
private struct Tray: Codable, Identifiable {
    var id: String
    @Reference(to: Bin.self, .parent) var binID: Bin.ID?
}

private struct Pallet: Codable, Identifiable {
    var id: String
}

/// Removed with its pallet.
private struct Gadget: Codable, Identifiable {
    var id: String
    @Reference(to: Pallet.self, .deleteSelf) var palletID: Pallet.ID?
}

/// Removed with its gadget, so with its gadget's pallet too.
private struct Cog: Codable, Identifiable {
    var id: String
    @Reference(to: Gadget.self, .deleteSelf) var gadgetID: Gadget.ID?
}

private struct Sticker: Codable, Identifiable {
    var id: String
}

/// A removed sticker leaves the list.
private struct Jar: Codable, Identifiable {
    var id: String
    @References(to: Sticker.self) var stickerIDs: [Sticker.ID]
}

/// Removed when any of its stickers is.
private struct Kit: Codable, Identifiable {
    var id: String
    @References(to: Sticker.self, .deleteSelf) var stickerIDs: [Sticker.ID]
}

/// The rules that keep references whole: only the database sets them, and removing a target applies each
/// reference's action.
struct ReferenceIntegrityTests {
    func open() throws -> LocalDatabase {
        try LocalDatabase(for: [Bin.self, Widget.self, Tray.self, Pallet.self, Gadget.self, Cog.self, Sticker.self, Jar.self, Kit.self], file: nil)
    }

    /// `text` as a JSON object, as the server sends it.
    func json(_ text: String) -> JSONRepresentation {
        JSONRepresentation(text: text)!
    }

    @Test func anAppSaveKeepsTheStoredReference() throws {
        let database = try open()
        try database.receive(json(#"{"binID":"b1","id":"w1","name":"Old"}"#), type: "Widget", id: "w1")
        try database.transaction { $0.insert(Widget(id: "w1", name: "New")) }
        #expect(try database.row("w1").value == json(#"{"binID":"b1","id":"w1","name":"New"}"#))
    }

    @Test func aNewValueSavedByTheAppHoldsNoReference() throws {
        let database = try open()
        let widget = try JSONDecoder().decode(Widget.self, from: Data(#"{"binID":"b1","id":"w1","name":"N"}"#.utf8))
        try database.transaction { $0.insert(widget) }
        #expect(try database.row("w1").value == json(#"{"id":"w1","name":"N"}"#), "Only the database sets references.")
    }

    @Test func aServerValueMayReferenceATargetNotYetArrived() throws {
        let database = try open()
        try database.receive(json(#"{"binID":"missing","id":"w1","name":"N"}"#), type: "Widget", id: "w1")
        #expect(try database.fetch(Widget.self, id: "w1")?.binID == "missing")
    }

    @Test func removingATargetClearsANullifyReference() throws {
        let database = try open()
        try database.receive(json(#"{"id":"b1"}"#), type: "Bin", id: "b1")
        try database.receive(json(#"{"binID":"b1","id":"w1","name":"N"}"#), type: "Widget", id: "w1")
        try database.transaction { $0.delete(Bin.self, id: "b1") }
        let widget = try database.row("w1")
        #expect(widget.value == json(#"{"id":"w1","name":"N"}"#))
        #expect(widget.revert != nil, "The cleared reference is a change to send.")
    }

    @Test func removingAParentClearsTheReferenceAsCloudKitDoes() throws {
        let database = try open()
        try database.receive(json(#"{"id":"b1"}"#), type: "Bin", id: "b1")
        try database.receive(json(#"{"binID":"b1","id":"t1"}"#), type: "Tray", id: "t1")
        try database.transaction { $0.delete(Bin.self, id: "b1") }
        #expect(try database.row("t1").value == json(#"{"id":"t1"}"#), "The child stays.")
    }

    @Test func removingATargetRemovesDeleteSelfHoldersDownTheChain() throws {
        let database = try open()
        try database.receive(json(#"{"id":"p1"}"#), type: "Pallet", id: "p1")
        try database.receive(json(#"{"id":"g1","palletID":"p1"}"#), type: "Gadget", id: "g1")
        try database.receive(json(#"{"gadgetID":"g1","id":"c1"}"#), type: "Cog", id: "c1")
        try database.transaction { $0.delete(Pallet.self, id: "p1") }
        #expect(try database.fetch(Gadget.self, id: "g1") == nil)
        #expect(try database.fetch(Cog.self, id: "c1") == nil)
        #expect(try database.row("c1").revert != nil, "Each removal is a change to send.")
    }

    @Test func aRemovedTargetLeavesANullifyList() throws {
        let database = try open()
        try database.receive(json(#"{"id":"j1","stickerIDs":["s1","s2"]}"#), type: "Jar", id: "j1")
        try database.transaction { $0.delete(Sticker.self, id: "s1") }
        #expect(try database.fetch(Jar.self, id: "j1")?.stickerIDs == ["s2"])
        try database.transaction { $0.delete(Sticker.self, id: "s2") }
        #expect(try database.row("j1").value == json(#"{"id":"j1"}"#), "An empty list is left out.")
    }

    @Test func anyRemovedTargetRemovesADeleteSelfList() throws {
        let database = try open()
        try database.receive(json(#"{"id":"k1","stickerIDs":["s1","s2"]}"#), type: "Kit", id: "k1")
        try database.transaction { $0.delete(Sticker.self, id: "s2") }
        #expect(try database.fetch(Kit.self, id: "k1") == nil)
    }

    @Test func onlyTheTargetsZoneIsAffected() throws {
        let database = try open()
        try database.receive(json(#"{"binID":"b1","id":"w1","name":"N"}"#), type: "Widget", id: "w1", in: "Work")
        try database.transaction { $0.delete(Bin.self, id: "b1") }
        #expect(try database.fetch(Widget.self, id: "w1", in: "Work")?.binID == "b1")
    }

    @Test func aServerRemovalAppliesTheSameRules() throws {
        let database = try open()
        try database.receive(json(#"{"id":"b1"}"#), type: "Bin", id: "b1")
        try database.receive(json(#"{"binID":"b1","id":"w1","name":"N"}"#), type: "Widget", id: "w1")
        try database.receive(json(#"{"id":"p1"}"#), type: "Pallet", id: "p1")
        try database.receive(json(#"{"id":"g1","palletID":"p1"}"#), type: "Gadget", id: "g1")
        _ = try database.apply([.delete(LocalDatabase.Row.ID(type: "Bin", id: "b1", zone: nil))])
        _ = try database.apply([.merge(LocalDatabase.Row(id: LocalDatabase.Row.ID(type: "Pallet", id: "p1", zone: nil), json: nil, tag: nil))])
        #expect(try database.fetch(Widget.self, id: "w1")?.binID == nil)
        #expect(try database.fetch(Gadget.self, id: "g1") == nil)
    }
}
