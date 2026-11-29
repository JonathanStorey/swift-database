public import Foundation
import Versioning

extension Database {
    /// One stored value, as a sync engine sends and receives it.
    public struct Row: Identifiable, Sendable, Hashable {
        /// Where a value is stored: its type, its key and its partition.
        public struct ID: Sendable, Hashable {
            /// The registered type's name, such as `"Item"`.
            public var type: String
            /// The text of the value's `"id"`.
            public var key: String
            /// An app-defined grouping, such as a server zone, or `nil` for the default partition.
            public var partition: String?

            /// The location of the value with `key` of `type` in `partition`, or in the default partition when `nil`.
            public init(type: String, key: String, in partition: String? = nil) {
                self.type = type
                self.key = key
                self.partition = partition
            }
        }

        public var id: ID
        /// The value encoded as JSON, or `nil` when it was deleted.
        public var json: Data?
        /// Opaque bytes from the server, such as an eTag or sync metadata, or `nil` when there are none.
        ///
        /// A sync engine sets the server's new tag on each row the database sent, then saves the row.
        public var tag: Data?
        /// The difference that takes `json` back to the last synced value, or `nil` when in sync.
        ///
        /// Only the database sets it, on each row it hands out to send, so a row saved with one is our own
        /// upload coming back.
        var revert: JSONDifference?
        /// Whether the row came from the server, through `fetched(_:json:tag:)`.
        let isFetched: Bool

        /// A row from the app with `json`, or a deleted row when `json` is `nil`.
        ///
        /// Nothing is checked here. The database logs JSON it cannot read, or whose `"id"` disagrees with `id.key`,
        /// and stores it anyway.
        public init(id: ID, json: Data?) {
            self.init(id: id, json: json, tag: nil, revert: nil, isFetched: false)
        }

        init(id: ID, json: Data?, tag: Data?, revert: JSONDifference?, isFetched: Bool) {
            self.id = id
            self.json = json
            self.tag = tag
            self.revert = revert
            self.isFetched = isFetched
        }
    }
}

extension Database.Row {
    /// A row from the server with `json`, or a server deletion when `json` is `nil`, and the server's `tag`.
    ///
    /// When saved, it merges with any unsynced local changes.
    public static func fetched(_ id: ID, json: Data?, tag: Data?) -> Self {
        Self(id: id, json: json, tag: tag, revert: nil, isFetched: true)
    }

    /// Whether the row has changes the server has not confirmed yet.
    public var isPending: Bool { revert != nil }
}

extension Database.Row {
    /// A row for `value` in `partition`, which has never synced.
    ///
    /// The key is read back from the encoded `"id"`, so it always matches the stored JSON.
    ///
    /// - Precondition: `value` encodes as a JSON object whose `"id"` is a string or a number.
    public init<T: Codable & Identifiable>(_ value: T, in partition: String? = nil) {
        let json: Data
        do { json = try JSONEncoder().encode(value) } catch { preconditionFailure("Cannot encode \(T.self): \(error)") }
        guard let key = JSONRepresentation(data: json)?["id"]?.key else {
            preconditionFailure("\(T.self) does not encode its id as a string or number under \"id\"")
        }
        self.init(id: ID(type: String(describing: T.self), key: key, in: partition), json: json)
    }
}

extension JSONRepresentation {
    /// The JSON `data` parses to, or `nil` when it is not valid JSON.
    init?(data: Data) {
        guard let value = try? JSONDecoder().decode(JSONRepresentation.self, from: data) else { return nil }
        self = value
    }

    /// The text of an `"id"`: a string as is, or a number as written.
    var key: String? {
        switch self {
        case .string(let text), .number(let text): text
        default: nil
        }
    }
}
