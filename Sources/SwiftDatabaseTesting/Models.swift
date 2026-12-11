import Foundation
import SwiftDatabase

// The types the scenarios save, apart from the app's own, so a scenario never meets a type it cannot build. Each has
// an explicit initializer, since Swift 6.3 synthesizes no memberwise one for a type holding a reference.

/// A value with two properties to edit apart, in at most one folder.
struct Note: Codable, Identifiable {
    var id: String
    var title: String
    var body: String
    @Reference(from: \Folder.notes) var folder: Reference<Folder>

    init(id: String, title: String = "", body: String = "") {
        self.id = id
        self.title = title
        self.body = body
    }
}

/// Notes that go with their folder.
struct Folder: Codable, Identifiable {
    var id: String
    var name: String
    @References(to: Note.self, deleteRule: .cascade) var notes: References<Note>

    init(id: String, name: String = "") {
        self.id = id
        self.name = name
    }
}

/// A value whose bytes live in a file.
struct Photo: Codable, Identifiable {
    var id: String
    @Asset var image: Data?

    init(id: String, image: Data?) {
        self.id = id
        self.image = image
    }
}
