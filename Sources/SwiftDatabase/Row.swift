public import Foundation
import Versioning

extension Database {
    /// One stored value, as the database hands it to a sync engine inside a `Change`.
    ///
    /// Only the database and `Change` build rows, so a row's bookkeeping always matches its data.
    public struct Row: Identifiable, Sendable, Hashable {
        /// Where a value is stored: its type, its key and its partition.
        public struct ID: Sendable, Hashable {
            /// The registered type's name, such as `"Item"`.
            public let type: String
            /// The text of the value's `"id"`.
            public let key: String
            /// An app-defined grouping, such as a server zone, or `nil` for the default partition. Each partition is
            /// its own file.
            public let partition: String?

            /// The location of the value with `key` of `type` in `partition`, or in the default partition when `nil`.
            ///
            /// - Precondition: `partition` is 1 to 100 lowercase letters, digits, `-` or `_`, not starting with `_`.
            init(type: String, key: String, in partition: String? = nil) {
                precondition(partition?.isPartitionName ?? true, "Invalid partition name: \(partition ?? "")")
                self.type = type
                self.key = key
                self.partition = partition
            }
        }

        public let id: ID
        /// The value encoded as JSON, or `nil` when it was deleted.
        public let json: Data?
        /// Opaque bytes from the server, such as an eTag or sync metadata, or `nil` when there are none.
        ///
        /// A sync engine sets the server's new tag on each row the database sent, then saves the row.
        public var tag: Data?
        /// The difference that takes `json` back to the last synced value, or `nil` when in sync.
        ///
        /// Only the database sets it, on each row it hands out to send, so a row saved with one is our own
        /// upload coming back.
        var revert: JSONDifference?

        init(id: ID, json: Data?, tag: Data?, revert: JSONDifference? = nil) {
            self.id = id
            self.json = json
            self.tag = tag
            self.revert = revert
        }
    }
}

extension Database.Row {
    /// Whether the row came from `pendingChanges()`, so saving it again confirms what was sent.
    var isPending: Bool { revert != nil }
}

extension Database.Row {
    /// A row from the app for `value` in `partition`.
    ///
    /// The key is read back from the encoded `"id"`, so it always matches the stored JSON.
    ///
    /// - Precondition: `value` encodes as a JSON object whose `"id"` is a string or a number.
    init<T: Codable & Identifiable>(_ value: T, in partition: String? = nil) {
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
