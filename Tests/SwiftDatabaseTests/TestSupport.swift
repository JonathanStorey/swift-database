import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

/// A value in a zone named by its id.
struct Chore: Codable, Equatable, Identifiable {
    struct ID: Hashable, Codable, Sendable {
        var zone: String?
        var name: String
    }

    var id: ID
    var title: String
}

/// A value whose id is plain text, so it lives in the default zone.
struct Note: Codable, Equatable, Identifiable {
    var id: String
    var title: String
}

extension Database {
    /// The stored value, revert difference and tag in hex for the value whose id is `key`, of any type.
    func row(_ key: String) throws -> (value: JSONRepresentation?, revert: String?, tag: String?) {
        let row = try #require(execute(
            #"SELECT value, revert, CASE WHEN tag IS NULL THEN NULL ELSE hex(tag) END FROM "values" WHERE id ->> '$.id' = ?"#, [key]
        ).first)
        return (row[0].flatMap(JSONRepresentation.init(text:)), row[1], row[2])
    }

    /// Every stored identifier, in order.
    func ids() throws -> [String?] {
        try execute(#"SELECT id FROM "values" ORDER BY id"#).map { $0[0] }
    }
}

extension JSONRepresentation {
    init?(text: String) {
        guard let value = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(text.utf8)) else { return nil }
        self = value
    }
}
