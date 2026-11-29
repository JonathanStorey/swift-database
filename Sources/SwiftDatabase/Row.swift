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
        /// Opaque bytes from the server, such as an eTag or sync metadata, or `nil` when never synced.
        public var tag: Data?

        /// A row with `json`, or a deleted row when `json` is `nil`, and the server's `tag`.
        ///
        /// Nothing is checked here. The database logs JSON it cannot read, or whose `"id"` disagrees with `id.key`,
        /// and stores it anyway.
        public init(id: ID, json: Data?, tag: Data?) {
            self.id = id
            self.json = json
            self.tag = tag
        }
    }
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
        self.init(id: ID(type: String(describing: T.self), key: key, in: partition), json: json, tag: nil)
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
