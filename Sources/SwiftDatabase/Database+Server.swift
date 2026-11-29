public import Foundation
import Synchronization
import Versioning

#if canImport(os)
import os

private let logger = Logger(subsystem: "SwiftDatabase", category: "Database")
#endif

extension Database {
    /// Saves JSON that came from a server, along with the server's `tag`, such as an eTag or sync metadata.
    ///
    /// The JSON's `"id"` identifies the value within `type` and `partition`. When the stored value has local
    /// changes that have not synced, the two are merged: each type and property that conforms to `Mergeable`
    /// settles its own conflicts, and every remaining conflict keeps the `mergeStrategy` side. When the stored
    /// value was deleted locally, the deletion stands.
    ///
    /// JSON the type cannot read is still saved, so a newer server never loses data. Problems with the JSON are
    /// logged rather than thrown.
    ///
    /// - Returns: `false` when the JSON is invalid or has no `"id"`, so nothing was saved.
    @discardableResult
    public func save(downloaded json: Data, type: String, tag: Data, partition: String? = nil) throws(Error) -> Bool {
        guard let theirs = try? JSONDecoder().decode(JSONRepresentation.self, from: json) else {
            log("invalid JSON", type: type, id: nil, partition: partition)
            return false
        }
        guard let key = theirs["id"]?.key else {
            log("missing id", type: type, id: nil, partition: partition)
            return false
        }
        if let schema = schemas[type] {
            if !schema.contains(theirs) { log("incompatible with schema", type: type, id: key, partition: partition) }
        } else {
            log("unregistered item saved", type: type, id: key, partition: partition)
        }

        var strategy = merges[type] ?? DefaultMerge<JSONRepresentation>(using: nil)
        strategy.favoring = mergeStrategy
        let identity: [(any Sendable)?] = [type, partition ?? "", key]
        let isCorrupt = try connection.withLock { (connection) throws(Error) in
            try connection.transaction { (connection) throws(Error) in
                let row = try connection.execute(
                    #"SELECT value, pending FROM "values" WHERE type = ? AND partition = ? AND key = ?"#,
                    identity
                ).first
                // Without local changes, the server's value is stored as is.
                var value: String? = theirs.description, pending: String? = nil, isCorrupt = false
                if let local = row?[1] ?? nil {
                    if let text = row?[0] ?? nil {
                        if let ours = JSONRepresentation(text: text), let base = ours.synced(before: local) {
                            // A value created locally and never synced has no common ancestor.
                            // With a side, the strategy settles every conflict, so keeping ours is only a guard.
                            let merged = (try? base == .null
                                ? strategy.merge(ours: ours, theirs: theirs)
                                : strategy.merge(base: base, ours: ours, theirs: theirs)) ?? ours
                            value = merged.description
                            pending = merged.difference(from: theirs).text
                        } else {
                            isCorrupt = true
                        }
                    } else {
                        // A local deletion stands, and stays pending against the server's latest value.
                        value = nil
                        pending = JSONRepresentation.null.difference(from: theirs).text
                    }
                }
                try connection.execute(
                    #"INSERT OR REPLACE INTO "values" (type, partition, key, tag, value, pending) VALUES (?, ?, ?, ?, ?, ?)"#,
                    identity + [tag, value, pending]
                )
                return isCorrupt
            }
        }
        if isCorrupt {
            log("unreadable local changes, kept server", type: type, id: key, partition: partition)
        }
        return true
    }

    /// Saves JSON text that came from a server. See `save(downloaded:type:tag:partition:)` for `Data`.
    @discardableResult
    public func save(downloaded json: String, type: String, tag: Data, partition: String? = nil) throws(Error) -> Bool {
        try save(downloaded: Data(json.utf8), type: type, tag: tag, partition: partition)
    }

    /// Reports a problem with one item, in the form `(type: "Item", id: "42", partition: nil) message`.
    func log(_ message: String, type: String, id: String?, partition: String?) {
        let text = "(type: \"\(type)\", id: \(id.quoted), partition: \(partition.quoted)) \(message)"
        #if canImport(os)
        logger.debug("\(text, privacy: .public)")
        #else
        FileHandle.standardError.write(Data((text + "\n").utf8))
        #endif
    }
}

extension JSONRepresentation {
    /// The JSON `text` parses to, or `nil` when it is not valid JSON.
    init?(text: String) {
        guard let value = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(text.utf8)) else { return nil }
        self = value
    }
}

private extension JSONDifference {
    /// The difference encoded as JSON text, or `nil` when it is empty.
    var text: String? {
        guard !isEmpty, let data = try? JSONEncoder().encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension JSONRepresentation {
    /// This value as it was at the last sync, before the `pending` changes, or `nil` when they cannot be read.
    /// A value created locally and never synced was `null`.
    func synced(before pending: String) -> JSONRepresentation? {
        guard let difference = try? JSONDecoder().decode(JSONDifference.self, from: Data(pending.utf8)) else { return nil }
        return applying(difference.inverted())
    }

    /// The text of an `"id"`: a string as is, or a number as written.
    var key: String? {
        switch self {
        case .string(let text), .number(let text): text
        default: nil
        }
    }
}

private extension String? {
    /// The text in quotes, or `nil`.
    var quoted: String { map { "\"\($0)\"" } ?? "nil" }
}
