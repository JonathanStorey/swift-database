import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// `Batch.update`: an edit applied to the value saved when the transaction writes, so nothing saved in between is lost.
struct BatchUpdateTests {
    struct Job: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        var opens: Int = 0
        var isDone: Bool = false
        var isArchived: Bool = false

        /// Computed, so no predicate can read it in SQLite.
        var loudTitle: String { title.uppercased() }
    }

    struct Label: Codable, Identifiable {
        var id: String
        var name: String
        @References var tasks: [Job]

        init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    struct Preferences: Codable, Equatable {
        var launches: Int
    }

    let types: [any Codable.Type] = [Job.self, Label.self, Preferences.self]

    /// Every transaction `body` commits, as observers hear them.
    func transactions(on database: TaggedDatabase, _ body: () throws -> Void) rethrows -> [TaggedDatabase.Transaction] {
        let heard = Mutex<[TaggedDatabase.Transaction]>([])
        let observer = database.observe { transaction in heard.withLock { $0.append(transaction) } }
        try body()
        database.waitForObservers()
        _ = observer
        return heard.withLock { $0 }
    }

    @Test func anUpdateKeepsWhatWasSavedSinceTheAppRead() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        try database.transaction { $0.insert(Job(id: "1", title: "A")) }
        var stale: Job = try #require(try database.fetch(Job.self, id: "1"))
        try database.transaction { $0.update(Job.self, id: "1") { $0.title = "Renamed" } }

        try database.transaction { $0.update(Job.self, id: "1") { $0.opens += 1 } }
        #expect(try database.fetch(Job.self, id: "1") == Job(id: "1", title: "Renamed", opens: 1))

        // Inserting a copy read earlier replaces what was saved since, which is what update avoids.
        stale.opens += 1
        try database.transaction { $0.insert(stale) }
        #expect(try database.fetch(Job.self, id: "1")?.title == "A")
    }

    @Test func anUpdateSeesEarlierChangesInItsTransaction() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        try database.transaction { batch in
            batch.insert(Job(id: "1", title: "A"))
            batch.update(Job.self, id: "1") { $0.opens += 1 }
            batch.update(Job.self, id: "1") { $0.opens += 1 }
        }
        #expect(try database.fetch(Job.self, id: "1")?.opens == 2)
    }

    @Test func whatIsMissingDeletedOrUnchangedIsLeftAsItIs() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        try database.transaction { $0.insert(Job(id: "1", title: "A")) }
        try database.save(server: [serverRow("2", type: "Job", json: Data(#"{"id":"2","title":"B"}"#.utf8), tag: "01")])
        try database.transaction { $0.delete(Job.self, id: "2") }

        let edits = Mutex(0)
        let heard = try transactions(on: database) {
            try database.transaction { batch in
                batch.update(Job.self, id: "missing") { _ in edits.withLock { $0 += 1 } }
                batch.update(Job.self, id: "2") { _ in edits.withLock { $0 += 1 } }
                batch.update(Job.self, id: "1") { $0.title = "A" }
            }
        }
        #expect(edits.withLock { $0 } == 0, "Neither a missing value nor a deleted one is edited.")
        #expect(heard.isEmpty, "An edit that changes nothing writes nothing.")
        #expect(try database.fetch(Job.self, id: "2") == nil)
    }

    @Test func anUnreadableValueIsLeftAsItIs() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        try database.save(server: [serverRow("1", type: "Job", json: Data(#"{"id":"1","title":7}"#.utf8), tag: "01")])
        try database.transaction { $0.update(Job.self, id: "1") { $0.title = "B" } }
        #expect(try database.row("1").value == JSONRepresentation(text: #"{"id":"1","title":7}"#))
    }

    @Test func aPredicateUpdatesEachValueItAccepts() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        try database.transaction { batch in
            batch.insert(Job(id: "1", title: "A", isDone: true))
            batch.insert(Job(id: "2", title: "B"))
            batch.insert(Job(id: "3", title: "C", isDone: true))
            batch.insert(Job(id: "4", title: "D", isDone: true), in: "work")
        }
        try database.transaction { batch in
            batch.update(Job.self, id: "2") { $0.isDone = true }
            batch.update(Job.self, where: #Predicate { $0.isDone }) { $0.isArchived = true }
        }
        let archived: [String] = try database.fetch(Job.self, where: #Predicate { $0.isArchived }).map(\.id)
        #expect(archived == ["1", "2", "3"], "Earlier changes count, and other zones are left alone.")
        #expect(try database.fetch(Job.self, id: "4", in: "work")?.isArchived == false)
    }

    @Test func aPredicateSQLiteCannotRunSavesNothing() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        #expect(throws: DatabaseError.self) {
            try database.transaction { batch in
                batch.insert(Job(id: "1", title: "A"))
                batch.update(Job.self, where: #Predicate { $0.loudTitle == "A" }) { $0.opens += 1 }
            }
        }
        #expect(try database.fetch(Job.self, id: "1") == nil)
    }

    @Test func aValueUnderAKeyIsUpdatedToo() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        try database.transaction { batch in
            batch.update(Preferences.self, forKey: "preferences") { $0.launches += 1 }
        }
        #expect(try database.fetch(forKey: "preferences", default: Preferences(launches: 0)).launches == 0,
                "Nothing stored is left as nothing.")
        try database.transaction { batch in
            batch.insert(Preferences(launches: 1), forKey: "preferences")
            batch.update(Preferences.self, forKey: "preferences") { $0.launches += 1 }
        }
        #expect(try database.fetch(forKey: "preferences", default: Preferences(launches: 0)).launches == 2)

        let unregistered = try TaggedDatabase(for: [Job.self], file: nil)
        #expect(throws: DatabaseError.self) {
            try unregistered.transaction { $0.update(Preferences.self, forKey: "preferences") { $0.launches += 1 } }
        }
    }

    @Test func referencesAndANewerVersionsKeysAreKept() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        // A newer version added `color`.
        try database.save(server: [serverRow("home", type: "Label", json: Data(#"{"color":"red","id":"home","name":"Home"}"#.utf8), tag: "01")])
        let home: Label = try #require(try database.fetch(Label.self, id: "home"))
        try database.transaction { try $0.insert(Job(id: "1", title: "A"), into: home.tasks) }

        try database.transaction { $0.update(Label.self, id: "home") { $0.name = "House" } }
        #expect(try database.fetch(Label.self, id: "home")?.name == "House")
        #expect(try database.fetch(\Label.tasks, of: "home").map(\.id) == ["1"], "The edit leaves the references alone.")
        #expect(try database.row("home").value?["color"] == .string("red"))
    }

    @Test func anUpdateIsAChangeToSend() throws {
        let database = try TaggedDatabase(for: types, file: nil)
        try database.save(server: [serverRow("1", type: "Job", json: Data(#"{"id":"1","title":"A"}"#.utf8), tag: "01")])
        #expect(try database.pending().isEmpty)
        try database.transaction { $0.update(Job.self, id: "1") { $0.opens = 3 } }
        #expect(try database.pending().map(\.id.type) == ["Job"])
        #expect(try database.row("1").tag == "01", "The tag is kept for the upload.")
    }
}

/// Compiling is most of the test: `Batch.update` takes a model whose conformances are isolated to the main actor, as the
/// rest of `Batch` does. The predicate reads no property, as `#Predicate` takes none that is isolated to an actor.
@MainActor struct MainActorModelTests {
    @Test func aModelOfTheMainActorIsUpdated() throws {
        let database = try TaggedDatabase(for: [MainActorJob.self], file: nil)
        try database.transaction { batch in
            batch.insert(MainActorJob(id: "1"))
            batch.insert(MainActorJob(id: "2"), forKey: "first")
            batch.update(MainActorJob.self, id: "1") { $0.opens += 1 }
            batch.update(MainActorJob.self, where: #Predicate { _ in true }) { $0.opens += 1 }
            batch.update(MainActorJob.self, forKey: "first") { $0.opens += 5 }
        }
        #expect(try database.fetch(MainActorJob.self, id: "1")?.opens == 2)
        #expect(try database.fetch(forKey: "first", default: MainActorJob(id: "none")).opens == 5)
    }
}

/// A model as an app whose default isolation is `MainActor` declares it, with its conformances isolated too.
@MainActor private struct MainActorJob: Codable, Identifiable {
    var id: String
    var opens: Int = 0
}
