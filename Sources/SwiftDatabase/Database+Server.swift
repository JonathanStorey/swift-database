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

        let merge = merges[type] ?? DefaultMerge<JSONRepresentation>(using: nil)
        let favoring = mergeStrategy
        let identity: [(any Sendable)?] = [type, partition ?? "", key]
        let result = try connection.withLock { (connection) throws(Error) in
            try connection.transaction { (connection) throws(Error) in
                let stored = try connection.execute(
                    #"SELECT value, pending FROM "values" WHERE type = ? AND partition = ? AND key = ?"#,
                    identity
                ).first
                let resolved = merge.resolved(theirs, value: stored?[0] ?? nil, pending: stored?[1] ?? nil, favoring: favoring)
                try connection.execute(
                    #"INSERT OR REPLACE INTO "values" (type, partition, key, tag, value, pending) VALUES (?, ?, ?, ?, ?, ?)"#,
                    identity + [tag, resolved.value, resolved.pending]
                )
                return resolved
            }
        }
        if result.isCorrupt {
            log("unreadable local changes, kept server", type: type, id: key, partition: partition)
        }
        for path in result.conflicts {
            log("merge conflict at \(path), kept \(favoring.name)", type: type, id: key, partition: partition)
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

extension DefaultMerge where Value == JSONRepresentation {
    /// What to store when the server sends `theirs` for a row holding `value` and `pending`, with the paths of
    /// any merge conflicts.
    ///
    /// Without local changes, the server's value is stored as is. With them, the last synced value is rebuilt
    /// from `pending` and the two sides merge, and the new `pending` is what local changes still add to `theirs`.
    /// Local changes that cannot be read are dropped in favor of the server, and `isCorrupt` is `true`.
    func resolved(
        _ theirs: JSONRepresentation,
        value: String?,
        pending: String?,
        favoring side: KeepMerge<JSONRepresentation>
    ) -> (value: String?, pending: String?, conflicts: [JSONRepresentation.Path], isCorrupt: Bool) {
        guard let pending else { return (theirs.description, nil, [], false) }
        guard let difference = try? JSONDecoder().decode(JSONDifference.self, from: Data(pending.utf8)) else {
            return (theirs.description, nil, [], true)
        }
        // A local deletion stands, and stays pending against the server's latest value.
        guard let value else { return (nil, JSONRepresentation.null.difference(from: theirs).text, [], false) }
        guard let ours = JSONRepresentation(text: value), let base = ours.applying(difference.inverted()) else {
            return (theirs.description, nil, [], true)
        }
        // A value created locally and never synced has no common ancestor.
        let result = merged(ours, theirs, base: base == .null ? nil : base, favoring: side)
        return (result.merged.description, result.merged.difference(from: theirs).text, result.conflicts, false)
    }
}

private extension DefaultMerge where Value == JSONRepresentation {
    /// `ours` merged with `theirs`, keeping `side` at each conflict, along with the path of every conflict.
    ///
    /// It merges without a side first, so a conflict reports its paths, and again with `side` only then.
    func merged(
        _ ours: JSONRepresentation,
        _ theirs: JSONRepresentation,
        base: JSONRepresentation?,
        favoring side: KeepMerge<JSONRepresentation>
    ) -> (merged: JSONRepresentation, conflicts: [JSONRepresentation.Path]) {
        var merge = self
        merge.favoring = nil
        do {
            return (try merge.merge(ours, theirs, base: base), [])
        } catch {
            merge.favoring = side
            return ((try? merge.merge(ours, theirs, base: base)) ?? ours, error.paths)
        }
    }

    /// `ours` merged with `theirs`, from `base` when there is one.
    func merge(_ ours: JSONRepresentation, _ theirs: JSONRepresentation, base: JSONRepresentation?) throws(MergeConflict) -> JSONRepresentation {
        if let base {
            try merge(base: base, ours: ours, theirs: theirs)
        } else {
            try merge(ours: ours, theirs: theirs)
        }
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
    /// The text of an `"id"`: a string as is, or a number as written.
    var key: String? {
        switch self {
        case .string(let text), .number(let text): text
        default: nil
        }
    }
}

private extension KeepMerge {
    var name: String {
        switch self {
        case .ours: "ours"
        case .theirs: "theirs"
        }
    }
}

private extension String? {
    /// The text in quotes, or `nil`.
    var quoted: String { map { "\"\($0)\"" } ?? "nil" }
}
