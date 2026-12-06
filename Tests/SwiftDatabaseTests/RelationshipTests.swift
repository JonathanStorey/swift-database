import CSQLite
@testable import SwiftDatabase
import Testing

/// How the database pairs `@Relationship` properties when it opens, from the types alone.
struct RelationshipTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    struct Photo: Codable, Identifiable {
        var id: Int
    }

    struct Album: Codable, Identifiable {
        var id: Int
        @Relationship var cover: Reference<Photo>?
        @Relationship(deleteRule: .cascade) var photos: [Reference<Photo>]
    }

    struct Person: Codable, Identifiable {
        var id: Int
        @Relationship(deleteRule: .cascade) var passport: Reference<Passport>?
        @Relationship var friends: [Reference<Person>]
    }

    struct Passport: Codable, Identifiable {
        var id: Int
        @Relationship var owner: Reference<Person>?
    }

    struct Directory: Codable, Identifiable {
        var id: Int
        @Relationship var parent: Reference<Directory>?
        @Relationship var children: [Reference<Directory>]
    }

    struct Message: Codable, Identifiable {
        var id: Int
        @Relationship var sender: Reference<Member>?
        @Relationship var recipients: [Reference<Member>]
    }

    struct Member: Codable, Identifiable {
        var id: Int
        @Relationship var messages: [Reference<Message>]
    }

    struct Page: Codable, Identifiable {
        var id: Int
        @Relationship(deleteRule: .cascade) var chapter: Reference<Chapter>?
    }

    struct Chapter: Codable, Identifiable {
        var id: Int
        @Relationship var pages: [Reference<Page>]
    }

    struct Student: Codable, Identifiable {
        var id: Int
        @Relationship(deleteRule: .cascade) var courses: [Reference<Course>]
    }

    struct Course: Codable, Identifiable {
        var id: Int
        @Relationship var students: [Reference<Student>]
    }

    struct Peer: Codable, Identifiable {
        var id: Int
        @Relationship(deleteRule: .cascade) var friends: [Reference<Peer>]
    }

    struct Outer: Codable, Identifiable {
        struct Inner: Codable {
            @Relationship var photo: Reference<Photo>?
        }

        var id: Int
        var inner: Inner
    }

    /// Each relationship the database pairs for `types`, as "target inverse kind", such as "Tag notes manyToMany".
    func pairs(_ types: [any Codable.Type]) throws -> [String: String] {
        try LocalDatabase(for: types, file: nil).relationships.mapValues { [$0.target, $0.inverse ?? "nil", $0.relationship.rawValue].joined(separator: " ") }
    }

    @Test func typesPointingAtEachOtherOncePairByShape() throws {
        #expect(try pairs([Note.self, Tag.self, Folder.self]) == [
            "Note.tags": "Tag notes manyToMany",
            "Tag.notes": "Note tags manyToMany",
            "Note.folder": "Folder notes oneToMany",
            "Folder.notes": "Note folder oneToMany",
            "Note.related": "Note related manyToMany",
        ])
        #expect(try pairs([Person.self, Passport.self]) == [
            "Person.passport": "Passport owner oneToOne",
            "Passport.owner": "Person passport oneToOne",
            "Person.friends": "Person friends manyToMany",
        ], "One property pointing at its own type is its own inverse.")
    }

    @Test func aTargetThatPointsNothingBackMakesPointers() throws {
        #expect(try pairs([Album.self, Photo.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"])
        #expect(try pairs([Album.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"], "An unregistered target points nothing back.")
    }

    @Test func twoPropertiesOnOneSideCannotBePaired() {
        let tree = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Directory.self], file: nil) }
        #expect(tree?.code == SQLITE_MISUSE)
        #expect(tree?.message == "Directory.children, Directory.parent all point between Directory and itself. Only one property on each side can, so they cannot be paired.")

        let roles = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Message.self, Member.self], file: nil) }
        #expect(roles?.code == SQLITE_MISUSE)
        #expect(roles?.message == "Member.messages, Message.recipients, Message.sender all point between Member and Message. Only one property on each side can, so they cannot be paired.")
    }

    @Test func severalPointersToOneTargetAreFine() throws {
        #expect(try pairs([Message.self]) == ["Message.sender": "Member nil toOne", "Message.recipients": "Member nil toMany"])
    }

    @Test func aRelationshipBelowTheTopLevelFailsTheOpen() {
        let error = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Outer.self, Photo.self], file: nil) }
        #expect(error?.code == SQLITE_MISUSE)
        #expect(error?.message == "Outer has a @Relationship below its top level. Only a top-level property can hold one.")
    }

    @Test func aHolderThatOwnsItsTargetsCanCascade() throws {
        #expect(try pairs([Album.self, Photo.self])["Album.photos"] == "Photo nil toMany", "A pointer.")
        #expect(try pairs([Person.self, Passport.self])["Person.passport"] == "Passport owner oneToOne", "A oneToOne.")
        #expect(try pairs([Note.self, Tag.self, Folder.self])["Folder.notes"] == "Note folder oneToMany", "The one side of a oneToMany.")
    }

    @Test func aHolderThatSharesItsTargetsCannotCascade() {
        let many = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Page.self, Chapter.self], file: nil) }
        #expect(many?.code == SQLITE_MISUSE)
        #expect(many?.message == "Page.chapter cascades, but Chapter.pages holds many, so deleting one Page would delete its Chapter and every other Page in it. Only a holder that owns its targets can cascade.")

        let shared = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Student.self, Course.self], file: nil) }
        #expect(shared?.code == SQLITE_MISUSE)
        #expect(shared?.message == "Student.courses cascades, but each Course is shared in a manyToMany, so deleting one Student would take it from every other. Only a holder that owns its targets can cascade.")

        let symmetric = #expect(throws: DatabaseError.self) { try LocalDatabase(for: [Peer.self], file: nil) }
        #expect(symmetric?.message == "Peer.friends cascades, but each Peer is shared in a manyToMany, so deleting one Peer would take it from every other. Only a holder that owns its targets can cascade.")
    }
}
