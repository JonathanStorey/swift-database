import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A key path through a `RawRepresentable` property's `rawValue` names the property itself, since the type encodes as
/// its raw value, so a predicate and a sort on it run in SQLite.
struct RawValueTests {
    struct PlayCount: RawRepresentable, Codable, Hashable, Sendable { var rawValue: Int }
    struct Song: Codable, Identifiable { var id: String; var plays: PlayCount }

    @Test func aRawValueKeyPathReadsThePropertyItself() throws {
        #expect(JSONRepresentation.Path(keyPath: \Song.plays.rawValue) == JSONRepresentation.Path(keyPath: \Song.plays))
        let database = try LocalDatabase(for: [Song.self], file: nil)
        try database.transaction { batch in
            batch.insert(Song(id: "a", plays: PlayCount(rawValue: 3)))
            batch.insert(Song(id: "b", plays: PlayCount(rawValue: 9)))
        }
        #expect(try database.fetch(Song.self, where: #Predicate { $0.plays.rawValue > 5 }).map(\.id) == ["b"])
        #expect(try database.fetch(Song.self, sortBy: [SortDescriptor(\.plays.rawValue, order: .reverse)]).map(\.id) == ["b", "a"])
    }
}
