import CSQLite
@testable import SwiftDatabase
import Testing

/// How the database pairs each `@Relationship(source:)` with the side it answers, keeps references unpaired, and checks
/// delete rules, when it opens.
struct RelationshipTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    struct Photo: Codable, Identifiable {
        var id: Int
    }

    struct Album: Codable, Identifiable {
        var id: Int
        @Reference var cover: Reference<Photo>?
        @References(to: Photo.self) var photos: [Reference<Photo>]
    }

    struct Person: Codable, Identifiable {
        var id: Int
        @Relationship(deleteRule: .cascade) var passport: Reference<Passport>?
        @Relationship(source: \Person.self) var friends: [Reference<Person>]
    }

    struct Passport: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Person.passport) var owner: Reference<Person>?
    }

    struct Directory: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Directory.children) var parent: Reference<Directory>?
        @Relationship(target: Directory.self, deleteRule: .cascade) var children: [Reference<Directory>]
    }

    struct Employee: Codable, Identifiable {
        var id: Int
        @Reference(to: Employee.self) var manager: Reference<Employee>?
    }

    struct User: Codable, Identifiable {
        var id: Int
        @Relationship(target: User.self) var following: [Reference<User>]
        @Relationship(source: \User.following) var followers: [Reference<User>]
    }

    struct Contact: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Contact.self) var friends: [Reference<Contact>]
        @Relationship(source: \Contact.self) var colleagues: [Reference<Contact>]
    }

    struct Message: Codable, Identifiable {
        var id: Int
        @Reference var sender: Reference<Member>?
        @Relationship var recipients: [Reference<Member>]
    }

    struct Member: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Message.recipients) var messages: [Reference<Message>]
    }

    struct Flight: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Airport.departures) var origin: Reference<Airport>?
        @Relationship(source: \Airport.arrivals) var destination: Reference<Airport>?
    }

    struct Airport: Codable, Identifiable {
        var id: String
        @Relationship(target: Flight.self) var departures: [Reference<Flight>]
        @Relationship(target: Flight.self) var arrivals: [Reference<Flight>]
    }

    struct Label: Codable, Identifiable {
        var id: Int
        @Relationship(target: Memo.self, deleteRule: .deny) var memos: [Reference<Memo>]
    }

    struct Memo: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Label.memos) var labels: [Reference<Label>]
    }

    struct Playlist: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .deny) var songs: [Reference<Song>]
    }

    struct Song: Codable, Identifiable {
        var id: Int
    }

    struct Record: Codable, Identifiable {
        var id: Int
        @Relationship(deleteRule: .deny) var disc: Reference<Disc>?
    }

    struct Disc: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Record.disc) var records: [Reference<Record>]
    }

    struct Poster: Codable, Identifiable {
        var id: Int
        @Reference var frame: Reference<Frame>?
    }

    struct Frame: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Poster.frame) var poster: Reference<Poster>?
    }

    struct Lost: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Photo.id) var photo: Reference<Photo>?
    }

    struct Hub: Codable, Identifiable {
        var id: Int
        @Relationship(target: Spoke.self) var spokes: [Reference<Spoke>]
        @Relationship(source: \Spoke.hub) var extra: [Reference<Spoke>]
    }

    struct Spoke: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Hub.spokes) var hub: Reference<Hub>?
    }

    struct Deck: Codable, Identifiable {
        var id: Int
        @Relationship(target: Photo.self) var slides: [Reference<Photo>]
    }

    struct Slide: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Deck.slides) var deck: Reference<Deck>?
    }

    struct Fan: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Band.fans) var likes: [Reference<Band>]
        @Relationship(source: \Band.fans) var follows: [Reference<Band>]
    }

    struct Band: Codable, Identifiable {
        var id: Int
        @Relationship(target: Fan.self) var fans: [Reference<Fan>]
    }

    struct Mirror: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Photo.self) var photo: Reference<Photo>?
    }

    struct Gallery: Codable, Identifiable {
        var id: Int
        @Relationship var photos: [Reference<Photo>]
    }

    struct Student: Codable, Identifiable {
        var id: Int
        @Relationship(target: Course.self, deleteRule: .cascade) var courses: [Reference<Course>]
    }

    struct Course: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Student.courses) var students: [Reference<Student>]
    }

    struct Page: Codable, Identifiable {
        var id: Int
        @Relationship(target: Chapter.self, deleteRule: .cascade) var chapter: Reference<Chapter>?
    }

    struct Chapter: Codable, Identifiable {
        var id: Int
        @Relationship(source: \Page.chapter) var pages: [Reference<Page>]
    }

    struct Outer: Codable, Identifiable {
        struct Inner: Codable {
            @Reference var photo: Reference<Photo>?
        }

        var id: Int
        var inner: Inner
    }

    /// Each relationship paired from the schemas of `types`, as "target inverse kind", such as "Tag notes manyToMany",
    /// followed by its delete rule unless it is `nullify`.
    func pairs(_ types: [any Codable.Type]) throws -> [String: String] {
        try LocalDatabase(for: types, file: nil).schemas.relationships().mapValues {
            ([$0.target, $0.inverse ?? "nil", $0.kind.rawValue] + ($0.deleteRule == .nullify ? [] : [$0.deleteRule.rawValue])).joined(separator: " ")
        }
    }

    /// The error pairing the schemas of `types` throws.
    func refusal(_ types: [any Codable.Type]) -> DatabaseError? {
        #expect(throws: DatabaseError.self) { try LocalDatabase(for: types, file: nil).schemas.relationships() }
    }

    @Test func eachSourcePairsWithTheTargetItAnswers() throws {
        #expect(try pairs([Note.self, Tag.self, Folder.self]) == [
            "Note.tags": "Tag notes manyToMany",
            "Tag.notes": "Note tags manyToMany",
            "Folder.notes": "Note folder oneToMany cascade",
            "Note.folder": "Folder notes oneToMany",
            "Note.related": "Note nil toMany",
        ])
        #expect(try pairs([Person.self, Passport.self]) == [
            "Person.passport": "Passport owner oneToOne cascade",
            "Passport.owner": "Person passport oneToOne",
            "Person.friends": "Person friends manyToMany",
        ], "A source of itself is its own other side.")
    }

    @Test func aTypeMayRelateToItselfInSeveralWays() throws {
        #expect(try pairs([Directory.self]) == [
            "Directory.children": "Directory parent oneToMany cascade",
            "Directory.parent": "Directory children oneToMany",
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
            "Airport.departures": "Flight origin oneToMany",
            "Flight.origin": "Airport departures oneToMany",
            "Airport.arrivals": "Flight destination oneToMany",
            "Flight.destination": "Airport arrivals oneToMany",
        ])
        #expect(try pairs([Message.self, Member.self]) == [
            "Message.sender": "Member nil toOne",
            "Message.recipients": "Member messages manyToMany",
            "Member.messages": "Message recipients manyToMany",
        ], "A pointer sits beside a pair to the same target.")
    }

    @Test func aReferenceIsAPointer() throws {
        #expect(try pairs([Album.self, Photo.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"])
        #expect(try pairs([Album.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"], "An unregistered target answers nothing.")
        #expect(try pairs([Employee.self]) == ["Employee.manager": "Employee nil toOne"], "A reference to its own type points one way.")
        #expect(throws: Never.self, "Nothing need answer a reference.") { try pairs([Poster.self]) }
    }

    @Test func denyFitsAHolderOfMany() throws {
        #expect(try pairs([Label.self, Memo.self])["Label.memos"] == "Memo labels manyToMany deny")
        #expect(try pairs([Playlist.self, Song.self])["Playlist.songs"] == "Song nil toMany deny", "Even a pointer.")
    }

    @Test func aSourceThatDoesNotAnswerFailsThePairing() {
        let missing = refusal([Lost.self, Photo.self])
        #expect(missing?.code == SQLITE_MISUSE)
        #expect(missing?.message == "Lost.photo answers Photo.id, but Photo has no such relationship.")

        let answering = refusal([Hub.self, Spoke.self])
        #expect(answering?.message == "Hub.extra answers Spoke.hub, but Spoke.hub answers another relationship itself. Only a declaring side can be answered.")

        let elsewhere = refusal([Deck.self, Slide.self, Photo.self])
        #expect(elsewhere?.message == "Slide.deck answers Deck.slides, but Deck.slides targets Photo, not Slide.")

        let twice = refusal([Fan.self, Band.self])
        #expect(twice?.message == "Band.fans is answered by both Fan.follows and Fan.likes. Only one property can answer it.")

        let reference = refusal([Frame.self, Poster.self])
        #expect(reference?.message == "Frame.poster answers Poster.frame, but Poster.frame is a reference, which nothing answers. Declare it with @Relationship instead.")

        let itself = refusal([Mirror.self, Photo.self])
        #expect(itself?.message == "Mirror.photo answers itself, but it points at Photo, not Mirror.")
    }

    @Test func aRelationshipNothingAnswersFailsThePairing() {
        let unanswered = refusal([Gallery.self, Photo.self])
        #expect(unanswered?.code == SQLITE_MISUSE)
        #expect(unanswered?.message == "Gallery.photos is a relationship, but nothing answers it. Answer it on Photo with @Relationship(source: \\Gallery.photos), or make it @References.")
        #expect(refusal([Message.self])?.message == "Message.recipients is a relationship, but nothing answers it. Answer it on Member with @Relationship(source: \\Message.recipients), or make it @References.", "An unregistered type answers nothing.")
    }

    @Test func aDeleteRuleThatDoesNotFitFailsThePairing() {
        let shared = refusal([Student.self, Course.self])
        #expect(shared?.message == "Student.courses cascades, but Course.students holds many, so each Course may belong to others. Only a relationship whose source holds one can cascade.")

        let parent = refusal([Page.self, Chapter.self])
        #expect(parent?.message == "Page.chapter cascades, but Chapter.pages holds many, so each Chapter may belong to others. Only a relationship whose source holds one can cascade.")

        let one = refusal([Record.self, Disc.self])
        #expect(one?.message == "Record.disc denies, but it holds one Disc that others may hold too. Only a relationship holding many, or a one-to-one, can deny.")
    }

    @Test func aRelationshipBelowTheTopLevelFailsThePairing() {
        let error = refusal([Outer.self, Photo.self])
        #expect(error?.code == SQLITE_MISUSE)
        #expect(error?.message == "Outer has a @Relationship or @Reference below its top level. Only a top-level property can hold one.")
    }
}
