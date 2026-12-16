import CSQLite
import Foundation
import Synchronization
import Versioning

/// Asset files live in one folder beside the database file, each named for its bytes: the `Checksum` of the file as a
/// `UUID` string with an `.asset` extension. A value stores only that name, a relative URL, in each top-level property
/// its schema marks `"x-asset"`, so the folder can move, as an app's container does on iOS, without rewriting a value.
///
/// Every value coming in, from the app or a server, has each asset file copied into the folder, unless the folder
/// already holds the same bytes, and the name stored in its place. The copy runs before the write takes the lock, so
/// hashing and copying a large file never holds up another read or write. Every value going out, to the app or a
/// server, has each name resolved to the file's URL.
///
/// A file is deleted in the transaction that leaves no value or base naming it, unless a context's undo can still
/// write back a value naming it. A file left behind, such as by a crash between copying and saving, is deleted when the
/// database opens.
extension Database {
    /// Each asset file `values` name, by the text the value holds, copied into the folder and named for its bytes, or
    /// kept as given when it cannot be read, as `adopt(_:adopted:)` keeps it.
    ///
    /// A write calls this before it takes the lock, then stores the names it found, so the time hashing and copying
    /// take holds up nothing else. The value is parsed here and again under the lock, which costs far less than
    /// reading a file.
    func adoptedAssets(in values: [(type: String, json: Data)]) -> [String: String] {
        var adopted: [String: String] = [:]
        for (type, json) in values {
            guard let keys = assetKeys[type], case .object(let object)? = JSONRepresentation(object: json) else { continue }
            for (key, value) in object where keys.contains(key) {
                guard case .string(let text) = value, adopted[text] == nil else { continue }
                adopted[text] = adopt(text, adopted: [:])
            }
        }
        return adopted
    }

    /// `value`, a JSON object of `type`, with each asset file copied into the folder and named for its bytes, taking
    /// the name `adopted` found before the lock where the file is still there.
    ///
    /// A URL that is not a readable file is logged and kept as given.
    func adoptingAssets(in value: JSONRepresentation, type: String, adopted: [String: String] = [:]) -> JSONRepresentation {
        mappingAssets(in: value, type: type) { text in adopt(text, adopted: adopted) }
    }

    /// `value`, a JSON object of `type`, with each stored asset name resolved to the file's URL.
    func resolvingAssets(in value: JSONRepresentation, type: String) -> JSONRepresentation {
        mappingAssets(in: value, type: type) { text in
            text.isAssetName ? assets.appending(path: text).absoluteString : text
        }
    }

    /// `json`, the stored text of a value of `type`, with each asset name resolved to the file's URL.
    ///
    /// Every read of a type with assets passes through here, so the text is walked once, byte by byte, rather than
    /// parsed into a tree and printed again: an asset is a top-level string, so only a string value at depth one whose
    /// key is an asset property and whose text is an asset name is replaced. A name holds only letters, digits and
    /// hyphens, and a file URL is percent-encoded, so neither needs escaping.
    func resolvingAssets(in json: Data, type: String) -> Data {
        guard let keys = assetKeys[type] else { return json }
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
        var resolved = Data()
        // The bytes already copied into `resolved`, up to this offset.
        var copied: Int = json.startIndex
        // How deep the walk is: 1 inside the value's own object.
        var depth: Int = 0
        // Where the string being read starts, after its opening quote, or `nil` outside a string.
        var start: Int?
        var escaped: Bool = false
        // The last top-level key read, and whether its value comes next.
        var key: Data?
        var isValue: Bool = false
        for (offset, byte) in zip(json.indices, json) {
            if let opened = start {
                if escaped { escaped = false; continue }
                if byte == backslash { escaped = true; continue }
                guard byte == quote else { continue }
                start = nil
                guard depth == 1 else { continue }
                let text: Data = json[opened..<offset]
                guard isValue else { key = text; continue }
                isValue = false
                guard let key, keys.contains(String(decoding: key, as: UTF8.self)), text.count == 42 else { continue }
                let name = String(decoding: text, as: UTF8.self)
                guard name.isAssetName else { continue }
                resolved.append(json[copied..<opened])
                resolved.append(contentsOf: assets.appending(path: name).absoluteString.utf8)
                copied = offset
                continue
            }
            switch byte {
            case quote: start = offset + 1
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: ":") where depth == 1: isValue = true
            case UInt8(ascii: ",") where depth == 1: isValue = false
            default: break
            }
        }
        guard copied > json.startIndex else { return json }
        resolved.append(json[copied...])
        return resolved
    }

    /// Deletes each asset file that no stored value or base names, and any copy left unfinished, as the database opens.
    ///
    /// A save copies its files in before it takes SQLite's write lock, and checks under the lock that each is still
    /// there, copying again any this sweep deleted. The sweep takes that lock too, so no save, in this process or
    /// another on the same file such as an app extension, commits a value naming a file the sweep deletes.
    func removeUnusedAssets() throws(Error) {
        try connection.withLock { (connection) throws(Error) in
            try connection.transaction { (connection) throws(Error) in
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: assets.path(percentEncoded: false)) else { return }
                var used: Set<String> = []
                for columns in try connection.execute(#"SELECT value, base FROM "values" WHERE value LIKE '%.asset%' OR base LIKE '%.asset%'"#) {
                    for case let text as String in columns { used.formUnion(text.assetNames) }
                }
                for name in names where !used.contains(name) && (name.isAssetName || name.hasPrefix(".")) {
                    try? FileManager.default.removeItem(at: assets.appending(path: name))
                }
            }
        }
    }

    /// Has the connection note the text of each row of a type with assets that a write changes or deletes, in the
    /// temporary table `"dropped assets"`, so `removeDroppedAssets(keeping:in:)` finds the files it may have let go
    /// of, whichever path wrote it, without a write saying so.
    func noteDroppedAssets() throws(Error) {
        guard !assetKeys.isEmpty else { return }
        let types: String = assetKeys.keys.sorted().map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ", ")
        let condition: String = "old.type IN (\(types)) AND (old.value LIKE '%.asset%' OR old.base LIKE '%.asset%')"
        let note: String = #"BEGIN INSERT INTO "dropped assets" VALUES (old.value), (old.base); END"#
        try execute(#"CREATE TEMP TABLE IF NOT EXISTS "dropped assets" (text TEXT)"#)
        try execute(#"CREATE TEMP TRIGGER IF NOT EXISTS "asset replaced" AFTER UPDATE OF value, base ON main."values" WHEN "# + condition + " " + note)
        try execute(#"CREATE TEMP TRIGGER IF NOT EXISTS "asset deleted" AFTER DELETE ON main."values" WHEN "# + condition + " " + note)
    }

    /// Deletes each asset file a row named before this transaction changed or deleted it, when no value or base names
    /// it now and no context's undo can write back a value naming it. It runs last in the transaction, holding
    /// SQLite's write lock, so no save, here or in another process, commits a value naming the file in between.
    ///
    /// A row in `changed` that still names its file, such as a value edited apart from its asset, keeps it without
    /// reading another row. Only a file still unaccounted for costs one read of every row naming an asset.
    func removeDroppedAssets(keeping changed: Set<Snapshot.ID>, in connection: borrowing Connection) throws(Error) {
        guard !assetKeys.isEmpty else { return }
        var dropped: Set<String> = []
        for columns in try connection.execute(#"DELETE FROM temp."dropped assets" RETURNING text"#) {
            if let text = columns.first as? String { dropped.formUnion(text.assetNames) }
        }
        dropped.subtract(heldAssets.withLock { $0.values.reduce(into: Set<String>()) { $0.formUnion($1) } })
        guard !dropped.isEmpty else { return }
        for id in changed where assetKeys[id.type] != nil {
            guard let stored = try connection.stored(id.key) else { continue }
            for text in [stored.value, stored.base] { dropped.subtract(text?.assetNames ?? []) }
        }
        guard !dropped.isEmpty else { return }
        for columns in try connection.execute(#"SELECT value, base FROM "values" WHERE value LIKE '%.asset%' OR base LIKE '%.asset%'"#) {
            for case let text as String in columns { dropped.subtract(text.assetNames) }
        }
        for name in dropped { try? FileManager.default.removeItem(at: assets.appending(path: name)) }
    }

    /// The asset files `value`, a value of `type` as a context holds it, names in the folder, by name.
    func assetNames(in value: JSONRepresentation?, type: String) -> Set<String> {
        guard let keys = assetKeys[type], case .object(let object)? = value else { return [] }
        var names: Set<String> = []
        for (key, value) in object where keys.contains(key) {
            guard case .string(let text) = value, let name = URL(string: text)?.lastPathComponent, name.isAssetName else { continue }
            names.insert(name)
        }
        return names
    }

    /// The name of the file at `text` once it is in the folder, or `text` itself when it cannot be read.
    ///
    /// The name `adopted` holds for `text`, found before the lock, is taken as long as its file is still there. One
    /// another database's sweep deleted in between is copied again.
    private func adopt(_ text: String, adopted: [String: String]) -> String {
        if text.isAssetName { return text }
        if let name = adopted[text],
           name == text || FileManager.default.fileExists(atPath: assets.appending(path: name).path(percentEncoded: false)) {
            return name
        }
        guard let url = URL(string: text), url.isFileURL else {
            warn("asset \(text) is not a file URL, kept as given: an @Asset points at a file on this device")
            return text
        }
        // A value read from this database, saved again.
        if url.lastPathComponent.isAssetName,
           url.resolvingSymlinksInPath().path(percentEncoded: false)
            == assets.appending(path: url.lastPathComponent).resolvingSymlinksInPath().path(percentEncoded: false) {
            return url.lastPathComponent
        }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else {
            reportAsset("asset \(text) cannot be read, kept as given")
            return text
        }
        let name = data.assetName
        let file = assets.appending(path: name)
        guard !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return name }
        // Copied under a hidden name, then renamed, so the folder never holds part of a file under an asset's name.
        let partial = assets.appending(path: "." + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: partial)
            try FileManager.default.moveItem(at: partial, to: file)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
                reportAsset("asset \(text) cannot be copied, kept as given: \(error.localizedDescription)")
                return text
            }
        }
        return name
    }

    /// Reports an asset file kept as given, so the value names a file outside the folder that may go away, such as a
    /// temporary file, to the log, as a runtime warning, and to `onDatabaseError(perform:)`, so the app can tell the
    /// user the file was not saved. It runs inside a write, so the handler hears it once the main actor is free.
    private func reportAsset(_ message: String) {
        Task { [weak self] in await self?.report(.invalidValue(message), "The value was saved without its file") }
    }

    /// `value` with `transform` applied to the text of each asset property of `type`.
    private func mappingAssets(in value: JSONRepresentation, type: String, _ transform: (String) -> String) -> JSONRepresentation {
        guard let keys = assetKeys[type], case .object(let object) = value else { return value }
        return .object(object.map { pair in
            guard keys.contains(pair.key), case .string(let text) = pair.value else { return pair }
            return (key: pair.key, value: .string(transform(text)))
        })
    }
}

extension Data {
    /// The name of a file holding these bytes: their `Checksum` as a `UUID` string, with an `.asset` extension.
    var assetName: String {
        checksum(using: Digester(encoding: .bytes)).uuid.uuidString + ".asset"
    }
}

extension String {
    /// Whether this is the name of an asset file: a `UUID` string with an `.asset` extension.
    var isAssetName: Bool {
        hasSuffix(".asset") && UUID(uuidString: String(dropLast(6))) != nil
    }

    /// The asset names this stored text holds, as quoted strings.
    var assetNames: [String] {
        split(separator: "\"").map(String.init).filter(\.isAssetName)
    }
}

extension [String: JSONSchema] {
    /// The asset properties of each type that has any, keyed by type name.
    ///
    /// - Throws: `DatabaseError.schema` for a type with an asset below its top level, which no server
    ///   can send as a file.
    func assetKeys() throws(DatabaseError) -> [String: Set<String>] {
        var keys: [String: Set<String>] = [:]
        for (type, schema) in self {
            var top: Set<String> = []
            if case .object(let properties, _) = schema {
                top = Set(properties.filter { $0.value.annotations.contains(.keyword("asset")) }.map(\.key))
            }
            guard schema.json.count(of: "x-asset") == top.count else {
                throw .schema("\(type) has an @Asset below its top level. Only a top-level property can hold one.")
            }
            if !top.isEmpty { keys[type] = top }
        }
        return keys
    }
}

extension JSONRepresentation {
    /// How many times `key` appears as an object's key, at any depth.
    func count(of key: String) -> Int {
        switch self {
        case .object(let object): object.reduce(0) { $0 + ($1.key == key ? 1 : 0) + $1.value.count(of: key) }
        case .array(let elements): elements.reduce(0) { $0 + $1.count(of: key) }
        default: 0
        }
    }
}
