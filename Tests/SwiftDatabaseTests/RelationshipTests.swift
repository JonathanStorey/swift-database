import CSQLite
@testable import SwiftDatabase
import Testing

/// How the database pairs `@Relationship` properties by the inverses they name when it opens.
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
        @Relationship var photos: [Reference<Photo>]
    }

    struct Person: Codable, Identifiable {
        var id: Int
        @Relationship(.oneToOne(inverse: "owner", deleteRule: .cascade)) var passport: Reference<Passport>?
        @Relationship(.manyToMany(inverse: "friends")) var friends: [Reference<Person>]
    }

    struct Passport: Codable, Identifiable {
        var id: Int
        @Relationship(.oneToOne(inverse: "passport")) var owner: Reference<Person>?
    }

    struct Directory: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToOne(inverse: "children")) var parent: Reference<Directory>?
        @Relationship(.oneToMany(inverse: "parent", deleteRule: .cascade)) var children: [Reference<Directory>]
    }

    struct Employee: Codable, Identifiable {
        var id: Int
        @Relationship var manager: Reference<Employee>?
    }

    struct User: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToMany(inverse: "followers")) var following: [Reference<User>]
        @Relationship(.manyToMany(inverse: "following")) var followers: [Reference<User>]
    }

    struct Contact: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToMany(inverse: "friends")) var friends: [Reference<Contact>]
        @Relationship(.manyToMany(inverse: "colleagues")) var colleagues: [Reference<Contact>]
    }

    struct Message: Codable, Identifiable {
        var id: Int
        @Relationship var sender: Reference<Member>?
        @Relationship(.manyToMany(inverse: "messages")) var recipients: [Reference<Member>]
    }

    struct Member: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToMany(inverse: "recipients")) var messages: [Reference<Message>]
    }

    struct Flight: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToOne(inverse: "departures")) var origin: Reference<Airport>?
        @Relationship(.manyToOne(inverse: "arrivals")) var destination: Reference<Airport>?
    }

    struct Airport: Codable, Identifiable {
        var id: String
        @Relationship(.oneToMany(inverse: "origin")) var departures: [Reference<Flight>]
        @Relationship(.oneToMany(inverse: "destination")) var arrivals: [Reference<Flight>]
    }

    struct Lost: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToOne(inverse: "lost")) var photo: Reference<Photo>?
    }

    struct Deck: Codable, Identifiable {
        var id: Int
        @Relationship var slides: [Reference<Photo>]
    }

    struct Slide: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToOne(inverse: "slides")) var deck: Reference<Deck>?
    }

    struct Page: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToOne(inverse: "pages")) var chapter: Reference<Chapter>?
    }

    struct Chapter: Codable, Identifiable {
        var id: Int
        @Relationship var pages: [Reference<Page>]
    }

    struct Item: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToOne(inverse: "items")) var bin: Reference<Bin>?
    }

    struct Bin: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToMany(inverse: "bin")) var items: [Reference<Item>]
    }

    struct Fan: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToMany(inverse: "fans")) var likes: [Reference<Band>]
        @Relationship(.manyToMany(inverse: "fans")) var follows: [Reference<Band>]
    }

    struct Band: Codable, Identifiable {
        var id: Int
        @Relationship(.manyToMany(inverse: "likes")) var fans: [Reference<Fan>]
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

    /// The error opening a database of `types` throws.
    func refusal(_ types: [any Codable.Type]) -> DatabaseError? {
        #expect(throws: DatabaseError.self) { try LocalDatabase(for: types, file: nil) }
    }

    @Test func eachSidePairsWithTheInverseItNames() throws {
        #expect(try pairs([Note.self, Tag.self, Folder.self]) == [
            "Note.tags": "Tag notes manyToMany",
            "Tag.notes": "Note tags manyToMany",
            "Note.folder": "Folder notes oneToMany",
            "Folder.notes": "Note folder oneToMany",
            "Note.related": "Note nil toMany",
        ])
        #expect(try pairs([Person.self, Passport.self]) == [
            "Person.passport": "Passport owner oneToOne",
            "Passport.owner": "Person passport oneToOne",
            "Person.friends": "Person friends manyToMany",
        ], "A property naming itself is its own inverse.")
    }

    @Test func aTypeMayRelateToItselfInSeveralWays() throws {
        #expect(try pairs([Directory.self]) == [
            "Directory.parent": "Directory children oneToMany",
            "Directory.children": "Directory parent oneToMany",
        ])
        #expect(try pairs([User.self]) == [
            "User.following": "User followers manyToMany",
            "User.followers": "User following manyToMany",
        ])
        #expect(try pairs([Contact.self]) == [
            "Contact.friends": "Contact friends manyToMany",
            "Contact.colleagues": "Contact colleagues manyToMany",
        ])
    }

    @Test func twoTypesMayRelateInSeveralRoles() throws {
        #expect(try pairs([Flight.self, Airport.self]) == [
            "Flight.origin": "Airport departures oneToMany",
            "Airport.departures": "Flight origin oneToMany",
            "Flight.destination": "Airport arrivals oneToMany",
            "Airport.arrivals": "Flight destination oneToMany",
        ])
        #expect(try pairs([Message.self, Member.self]) == [
            "Message.sender": "Member nil toOne",
            "Message.recipients": "Member messages manyToMany",
            "Member.messages": "Message recipients manyToMany",
        ], "A pointer sits beside a pair to the same target.")
    }

    @Test func aPropertyWithoutAKindIsAPointer() throws {
        #expect(try pairs([Album.self, Photo.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"])
        #expect(try pairs([Album.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"], "An unregistered target points nothing back.")
        #expect(try pairs([Employee.self]) == ["Employee.manager": "Employee nil toOne"], "A reference to its own type points one way.")
    }

    @Test func anInverseThatDoesNotAnswerFailsTheOpen() {
        let missing = refusal([Lost.self, Photo.self])
        #expect(missing?.code == SQLITE_MISUSE)
        #expect(missing?.message == "Lost.photo names Photo.lost as its inverse, but Photo has no such relationship.")

        let elsewhere = refusal([Deck.self, Slide.self, Photo.self])
        #expect(elsewhere?.message == "Slide.deck names Deck.slides as its inverse, but Deck.slides points at Photo, not Slide.")

        let pointer = refusal([Page.self, Chapter.self])
        #expect(pointer?.message == "Page.chapter is manyToOne, so its inverse Chapter.pages must be oneToMany, but it is a pointer.")

        let kind = refusal([Item.self, Bin.self])
        #expect(kind?.message == "Bin.items is manyToMany, so its inverse Item.bin must be manyToMany, but it is manyToOne.")

        let taken = refusal([Fan.self, Band.self])
        #expect(taken?.message == "Fan.follows names Band.fans as its inverse, but Band.fans names Fan.likes instead.")
    }

    @Test func aRelationshipBelowTheTopLevelFailsTheOpen() {
        let error = refusal([Outer.self, Photo.self])
        #expect(error?.code == SQLITE_MISUSE)
        #expect(error?.message == "Outer has a @Relationship below its top level. Only a top-level property can hold one.")
    }
}
