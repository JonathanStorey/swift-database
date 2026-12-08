import CSQLite
@testable import SwiftDatabase
import Testing

/// How the database pairs each `from:` with the reference it answers, keeps the rest unpaired as one-sided references,
/// and checks delete rules, when it opens.
struct RelationshipTests {
    typealias Note = ReferenceTests.Note
    typealias Tag = ReferenceTests.Tag
    typealias Folder = ReferenceTests.Folder

    struct Photo: Codable, Identifiable {
        var id: Int
    }

    struct Album: Codable, Identifiable {
        var id: Int
        @Reference var cover: Reference<Photo>
        @References(to: Photo.self) var photos: References<Photo>
    }

    struct Person: Codable, Identifiable {
        var id: Int
        @Reference(deleteRule: .cascade) var passport: Reference<Passport>
        @References(from: \Person.self) var friends: References<Person>
    }

    struct Passport: Codable, Identifiable {
        var id: Int
        @Reference(from: \Person.passport) var owner: Reference<Person>
    }

    struct Directory: Codable, Identifiable {
        var id: Int
        @Reference(from: \Directory.children) var parent: Reference<Directory>
        @References(to: Directory.self, deleteRule: .cascade) var children: References<Directory>
    }

    struct Employee: Codable, Identifiable {
        var id: Int
        @Reference(to: Employee.self) var manager: Reference<Employee>
    }

    struct User: Codable, Identifiable {
        var id: Int
        @References(to: User.self) var following: References<User>
        @References(from: \User.following) var followers: References<User>
    }

    struct Contact: Codable, Identifiable {
        var id: Int
        @References(from: \Contact.self) var friends: References<Contact>
        @References(from: \Contact.self) var colleagues: References<Contact>
    }

    struct Message: Codable, Identifiable {
        var id: Int
        @Reference var sender: Reference<Member>
        @References var recipients: References<Member>
    }

    struct Member: Codable, Identifiable {
        var id: Int
        @References(from: \Message.recipients) var messages: References<Message>
    }

    struct Flight: Codable, Identifiable {
        var id: Int
        @Reference(from: \Airport.departures) var origin: Reference<Airport>
        @Reference(from: \Airport.arrivals) var destination: Reference<Airport>
    }

    struct Airport: Codable, Identifiable {
        var id: String
        @References(to: Flight.self) var departures: References<Flight>
        @References(to: Flight.self) var arrivals: References<Flight>
    }

    struct Label: Codable, Identifiable {
        var id: Int
        @References(to: Memo.self, deleteRule: .deleteOrphans) var memos: References<Memo>
    }

    struct Memo: Codable, Identifiable {
        var id: Int
        @References(from: \Label.memos) var labels: References<Label>
    }

    struct Playlist: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .deleteOrphans) var songs: References<Song>
    }

    struct Song: Codable, Identifiable {
        var id: Int
    }

    struct Box: Codable, Identifiable {
        var id: Int
        @References(deleteRule: .cascade) var songs: References<Song>
    }

    struct Record: Codable, Identifiable {
        var id: Int
        @Reference(deleteRule: .deleteOrphans) var disc: Reference<Disc>
    }

    struct Disc: Codable, Identifiable {
        var id: Int
        @References(from: \Record.disc) var records: References<Record>
    }

    struct Poster: Codable, Identifiable {
        var id: Int
        @Reference var frame: Reference<Frame>
    }

    struct Frame: Codable, Identifiable {
        var id: Int
        @Reference(from: \Poster.frame) var poster: Reference<Poster>
    }

    struct Lost: Codable, Identifiable {
        var id: Int
        @Reference(from: \Photo.id) var photo: Reference<Photo>
    }

    struct Hub: Codable, Identifiable {
        var id: Int
        @References(to: Spoke.self) var spokes: References<Spoke>
        @References(from: \Spoke.hub) var extra: References<Spoke>
    }

    struct Spoke: Codable, Identifiable {
        var id: Int
        @Reference(from: \Hub.spokes) var hub: Reference<Hub>
    }

    struct Deck: Codable, Identifiable {
        var id: Int
        @References(to: Photo.self) var slides: References<Photo>
    }

    struct Slide: Codable, Identifiable {
        var id: Int
        @Reference(from: \Deck.slides) var deck: Reference<Deck>
    }

    struct Fan: Codable, Identifiable {
        var id: Int
        @References(from: \Band.fans) var likes: References<Band>
        @References(from: \Band.fans) var follows: References<Band>
    }

    struct Band: Codable, Identifiable {
        var id: Int
        @References(to: Fan.self) var fans: References<Fan>
    }

    struct Mirror: Codable, Identifiable {
        var id: Int
        @Reference(from: \Photo.self) var photo: Reference<Photo>
    }

    struct Gallery: Codable, Identifiable {
        var id: Int
        @References var photos: References<Photo>
    }

    struct Student: Codable, Identifiable {
        var id: Int
        @References(to: Course.self, deleteRule: .cascade) var courses: References<Course>
    }

    struct Course: Codable, Identifiable {
        var id: Int
        @References(from: \Student.courses) var students: References<Student>
    }

    struct Page: Codable, Identifiable {
        var id: Int
        @Reference(to: Chapter.self, deleteRule: .cascade) var chapter: Reference<Chapter>
    }

    struct Chapter: Codable, Identifiable {
        var id: Int
        @References(from: \Page.chapter) var pages: References<Page>
    }

    struct Outer: Codable, Identifiable {
        // Identifiable, as every holder of a reference is, yet below the top level, where none can be.
        struct Inner: Codable, Identifiable {
            var id: Int
            @Reference var photo: Reference<Photo>
        }

        var id: Int
        var inner: Inner
    }

    /// Each relationship paired from the schemas of `types`, as "target inverse kind", such as "Tag notes manyToMany",
    /// followed by its delete rule unless it is `nullify`.
    func pairs(_ types: [any Codable.Type]) throws -> [String: String] {
        // Values stored under keys hold the one-sided ones again, as DataStorageTests checks.
        try LocalDatabase(for: types, file: nil).schemas.relationships().filter { !$0.key.isStorageName }.mapValues {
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
        ], "A one-sided reference sits beside a pair to the same target.")
    }

    @Test func aReferenceNothingAnswersIsOneSided() throws {
        #expect(try pairs([Album.self, Photo.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"])
        #expect(try pairs([Album.self]) == ["Album.cover": "Photo nil toOne", "Album.photos": "Photo nil toMany"], "An unregistered target answers nothing.")
        #expect(try pairs([Employee.self]) == ["Employee.manager": "Employee nil toOne"], "A reference to its own type points one way.")
        #expect(throws: Never.self, "Nothing need answer a reference.") { try pairs([Poster.self]) }
        #expect(try pairs([Gallery.self, Photo.self]) == ["Gallery.photos": "Photo nil toMany"])
        #expect(try pairs([Message.self])["Message.recipients"] == "Member nil toMany", "An unregistered type answers nothing.")
    }

    @Test func anAnsweredReferenceIsARelationship() throws {
        #expect(try pairs([Poster.self, Frame.self]) == ["Poster.frame": "Frame poster oneToOne", "Frame.poster": "Poster frame oneToOne"])
    }

    @Test func deleteOrphansFitsAnyReference() throws {
        #expect(try pairs([Label.self, Memo.self])["Label.memos"] == "Memo labels manyToMany deleteOrphans")
        #expect(try pairs([Playlist.self, Song.self])["Playlist.songs"] == "Song nil toMany deleteOrphans", "Even a one-sided reference.")
        #expect(try pairs([Record.self, Disc.self])["Record.disc"] == "Disc records oneToMany deleteOrphans", "Even a holder of one.")
    }

    @Test func aSourceThatDoesNotAnswerFailsThePairing() {
        let missing = refusal([Lost.self, Photo.self])
        #expect(missing?.schemaMessage != nil)
        #expect(missing?.schemaMessage == "Lost.photo answers Photo.id, but Photo has no such reference.")

        let answering = refusal([Hub.self, Spoke.self])
        #expect(answering?.schemaMessage == "Hub.extra answers Spoke.hub, but Spoke.hub answers another reference itself. Only a reference without from: can be answered.")

        let elsewhere = refusal([Deck.self, Slide.self, Photo.self])
        #expect(elsewhere?.schemaMessage == "Slide.deck answers Deck.slides, but Deck.slides targets Photo, not Slide.")

        let twice = refusal([Fan.self, Band.self])
        #expect(twice?.schemaMessage == "Band.fans is answered by both Fan.follows and Fan.likes. Only one property can answer it.")

        let itself = refusal([Mirror.self, Photo.self])
        #expect(itself?.schemaMessage == "Mirror.photo answers itself, but it points at Photo, not Mirror.")
    }

    @Test func aDeleteRuleThatDoesNotFitFailsThePairing() {
        let oneSided = refusal([Box.self, Song.self])
        #expect(oneSided?.schemaMessage != nil)
        #expect(oneSided?.schemaMessage == "Box.songs cascades, but nothing answers it, so each Song may belong to others. Use .deleteOrphans to delete each Song nothing else refers to, or answer it on Song with @Reference(from: \\Box.songs).")

        let shared = refusal([Student.self, Course.self])
        #expect(shared?.schemaMessage == "Student.courses cascades, but Course.students holds many, so each Course may belong to others. Use .deleteOrphans to delete each Course nothing else refers to.")

        let parent = refusal([Page.self, Chapter.self])
        #expect(parent?.schemaMessage == "Page.chapter cascades, but Chapter.pages holds many, so each Chapter may belong to others. Use .deleteOrphans to delete each Chapter nothing else refers to.")
    }

    @Test func aReferenceBelowTheTopLevelFailsThePairing() {
        let error = refusal([Outer.self, Photo.self])
        #expect(error?.schemaMessage != nil)
        #expect(error?.schemaMessage == "Outer has a @Reference or @References below its top level. Only a top-level property can hold one.")
    }
}
