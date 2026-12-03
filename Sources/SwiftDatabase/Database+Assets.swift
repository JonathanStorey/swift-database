import CSQLite
import Foundation
import Synchronization
import Versioning

/// Asset files live in one folder beside the database file, each named for its bytes: the `Checksum` of the file as a
/// `UUID` string with an `.asset` extension. A value stores only that name, a relative URL, in each top-level property
/// its schema marks `"x-asset"`, so the folder can move, as an app's container does on iOS, without rewriting a value.
///
/// Every value coming in, from the app or a server, has each asset file copied into the folder, unless the folder
/// already holds the same bytes, and the name stored in its place. Every value going out, to the app or a server, has
/// each name resolved to the file's URL. A file no value or revert names is deleted when the database opens and after
/// a server deletes a zone or everything.
extension Database {
    /// `value`, a JSON object of `type`, with each asset file copied into the folder and named for its bytes.
    ///
    /// A URL that is not a readable file is logged and kept as given.
    func adoptingAssets(in value: JSONRepresentation, type: String) -> JSONRepresentation {
        mappingAssets(in: value, type: type, adopt)
    }

    /// `value`, a JSON object of `type`, with each stored asset name resolved to the file's URL.
    func resolvingAssets(in value: JSONRepresentation, type: String) -> JSONRepresentation {
        mappingAssets(in: value, type: type) { text in
            text.isAssetName ? assets.appending(path: text).absoluteString : text
        }
    }

    /// `json`, a JSON object of `type`, with each stored asset name resolved to the file's URL.
    func resolvingAssets(in json: Data, type: String) -> Data {
        guard assetKeys[type] != nil, let value = JSONRepresentation(data: json) else { return json }
        return Data(resolvingAssets(in: value, type: type).description.utf8)
    }

    /// Deletes each asset file that no stored value or revert names, and any copy left unfinished.
    ///
    /// It holds the connection, so no save is between copying a file and committing the value that names it.
    func removeUnusedAssets() throws(Error) {
        try connection.withLock { (connection) throws(Error) in
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: assets.path(percentEncoded: false)) else { return }
            var used: Set<String> = []
            for columns in try connection.execute(#"SELECT value, revert FROM "values" WHERE value LIKE '%.asset%' OR revert LIKE '%.asset%'"#) {
                for text in columns.compactMap({ $0 }) {
                    used.formUnion(text.split(separator: "\"").map(String.init).filter(\.isAssetName))
                }
            }
            for name in names where !used.contains(name) && (name.isAssetName || name.hasPrefix(".")) {
                try? FileManager.default.removeItem(at: assets.appending(path: name))
            }
        }
    }

    /// The name of the file at `text` once it is in the folder, or `text` itself when it cannot be read.
    private func adopt(_ text: String) -> String {
        if text.isAssetName { return text }
        guard let url = URL(string: text), url.isFileURL else {
            log("asset \(text) is not a file URL, kept as given")
            return text
        }
        // A value read from this database, saved again.
        if url.lastPathComponent.isAssetName,
           url.resolvingSymlinksInPath().path(percentEncoded: false)
            == assets.appending(path: url.lastPathComponent).resolvingSymlinksInPath().path(percentEncoded: false) {
            return url.lastPathComponent
        }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else {
            log("asset \(text) cannot be read, kept as given")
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
                log("asset \(text) cannot be copied, kept as given: \(error)")
                return text
            }
        }
        return name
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
}

extension [String: JSONSchema] {
    /// The asset properties of each type that has any, keyed by type name.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` for a type with an asset below its top level, which no server
    ///   can send as a file.
    func assetKeys() throws(DatabaseError) -> [String: Set<String>] {
        try keys(marked: "asset", by: "@Asset")
    }

    /// The properties of each type marked with the annotation `keyword`, keyed by type name, for the types that have
    /// any.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` for a type marked below its top level, naming `wrapper`.
    func keys(marked keyword: String, by wrapper: String) throws(DatabaseError) -> [String: Set<String>] {
        var keys: [String: Set<String>] = [:]
        for (type, schema) in self {
            var top: Set<String> = []
            if case .object(let properties, _) = schema {
                top = Set(properties.filter { $0.value.annotations.contains(.keyword(keyword)) }.map(\.key))
            }
            guard schema.json.count(of: "x-" + keyword) == top.count else {
                throw DatabaseError(code: SQLITE_MISUSE, message: "\(type) has a \(wrapper) below its top level. Only a top-level property can hold one.")
            }
            if !top.isEmpty { keys[type] = top }
        }
        return keys
    }
}

private extension JSONRepresentation {
    /// How many times `key` appears as an object's key, at any depth.
    func count(of key: String) -> Int {
        switch self {
        case .object(let object): object.reduce(0) { $0 + ($1.key == key ? 1 : 0) + $1.value.count(of: key) }
        case .array(let elements): elements.reduce(0) { $0 + $1.count(of: key) }
        default: 0
        }
    }
}
