public import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
public import SwiftDatabase
public import Versioning

/// Syncs a `Database` with a CouchDB server over its HTTP API, with one CouchDB database per store.
///
/// The default store is the CouchDB database `swiftdb_default`, and each named store is `swiftdb-` followed by its
/// name in lowercase base32, since CouchDB names allow only lowercase letters, digits and a few symbols. Each value is
/// one document with the id `<type>:<key>`, its `type` and `key`, and its JSON as text in a `json` field. A
/// document's `_rev` is its tag, so CouchDB refuses an upload made against an older revision.
///
/// Removing a store's CouchDB database removes that store on every device at its next sync.
public struct CouchSyncServer: SyncableServer {
    /// CouchDB's `last_seq` for a store's database: where its changes feed left off.
    public typealias Token = String

    let url: URL
    let authorization: String

    /// A server at `url`, such as `http://localhost:5984`, signed in with `username` and `password`.
    public init(url: URL, username: String, password: String) {
        self.url = url
        authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }

    /// Fetches `storage`'s changes feed since `token`, a page at a time, each with the sequence that ends it.
    ///
    /// A store whose database does not exist yet has nothing to fetch.
    public func fetch(since token: String?, in storage: Database.Storage?, schemas: [String: JSONSchema], batch: @Sendable ([Database.Change], String) throws -> Void) async throws {
        // One feed per store.
        guard let storage, let name = Self.databaseName(for: storage) else { return }
        var since = token ?? "0"
        while true {
            let response = try await request("GET", name, "_changes", query: [
                URLQueryItem(name: "include_docs", value: "true"),
                URLQueryItem(name: "since", value: since),
                URLQueryItem(name: "limit", value: String(Self.batchLimit)),
            ])
            if response.status == 404 { return }
            try response.check()
            let page = try JSONDecoder().decode(ChangesPage.self, from: response.data)
            try batch(page.results.compactMap { Self.change(from: $0, in: storage) }, page.lastSeq.text)
            since = page.lastSeq.text
            guard page.pending ?? (page.results.count < Self.batchLimit ? 0 : 1) > 0 else { return }
        }
    }

    /// Creates `storage`'s database when needed, then uploads `changes` in bulk requests of at most 500 documents.
    ///
    /// A document whose revision changed on the server is refused by CouchDB and left out, so the next fetch merges
    /// it. A removal of something the server never had is confirmed without a request.
    public func send(_ changes: [Database.Change], in storage: Database.Storage, schemas: [String: JSONSchema], batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        guard let name = Self.databaseName(for: storage) else { return }
        let created = try await request("PUT", name)
        // 412: it already exists.
        if created.status != 412 { try created.check() }
        var start = changes.startIndex
        while start < changes.endIndex {
            let end = min(start + Self.batchLimit, changes.endIndex)
            try await upload(changes[start..<end], to: name, batch: batch)
            start = end
        }
    }

    /// Every store with a database on the server.
    public func stores() async throws -> Set<Database.Storage>? {
        let response = try await request("GET", "_all_dbs")
        try response.check()
        return Set(try JSONDecoder().decode([String].self, from: response.data).compactMap(Self.storage(named:)))
    }

    private func upload(_ changes: ArraySlice<Database.Change>, to name: String, batch: @Sendable ([Database.Row.ID: Data?]) throws -> Void) async throws {
        var accepted: [Database.Row.ID: Data?] = [:], docs: [Document] = [], ids: [String: Database.Row.ID] = [:]
        for change in changes {
            let row = change.row
            let id = "\(row.id.type):\(row.id.key)"
            let rev = row.tag.map { String(decoding: $0, as: UTF8.self) }
            switch change {
            case .insert:
                docs.append(Document(id: id, rev: rev, type: row.id.type, key: row.id.key, json: String(decoding: row.json ?? Data(), as: UTF8.self)))
            case .remove:
                guard let rev else {
                    accepted.updateValue(nil, forKey: row.id)
                    continue
                }
                docs.append(Document(id: id, rev: rev, deleted: true))
            }
            ids[id] = row.id
        }
        if !docs.isEmpty {
            let response = try await request("POST", name, "_bulk_docs", body: try JSONEncoder().encode(["docs": docs]))
            try response.check()
            for result in try JSONDecoder().decode([BulkResult].self, from: response.data) {
                guard result.error == nil, let rev = result.rev, let id = ids[result.id] else { continue }
                accepted.updateValue(Data(rev.utf8), forKey: id)
            }
        }
        try batch(accepted)
    }

    /// Sends one request to `path` under the server's URL, and returns the body and status code.
    private func request(_ method: String, _ path: String..., query: [URLQueryItem] = [], body: Data? = nil) async throws -> Response {
        var target = url
        for component in path { target.append(path: component) }
        if !query.isEmpty { target.append(queryItems: query) }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return Response(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

extension CouchSyncServer {
    /// The most documents per bulk request and per page of the changes feed.
    static let batchLimit = 500
    /// The start of every database name this server uses.
    static let prefix = "swiftdb"
    /// Lowercase base32 digits, all allowed in CouchDB names.
    private static let digits = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)

    /// `storage`'s database name, or `nil` in memory.
    ///
    /// A 124-byte name becomes 199 base32 digits, so every name fits CouchDB's 238-character limit.
    static func databaseName(for storage: Database.Storage) -> String? {
        switch storage {
        case .default: return prefix + "_default"
        case .inMemory: return nil
        case .named(let name):
            var text: [UInt8] = [], buffer = 0, bits = 0
            for byte in name.utf8 {
                buffer = buffer << 8 | Int(byte)
                bits += 8
                while bits >= 5 {
                    bits -= 5
                    text.append(digits[buffer >> bits & 31])
                }
                buffer &= 1 << bits - 1
            }
            if bits > 0 { text.append(digits[buffer << (5 - bits) & 31]) }
            return prefix + "-" + String(decoding: text, as: UTF8.self)
        }
    }

    /// The store whose database is `name`, or `nil` for a database this server does not use.
    static func storage(named name: String) -> Database.Storage? {
        if name == prefix + "_default" { return .default }
        guard name.hasPrefix(prefix + "-") else { return nil }
        var bytes: [UInt8] = [], buffer = 0, bits = 0
        for character in name.utf8.dropFirst(prefix.utf8.count + 1) {
            guard let value = digits.firstIndex(of: character) else { return nil }
            buffer = buffer << 5 | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(buffer >> bits & 255))
            }
            buffer &= 1 << bits - 1
        }
        guard let text = String(bytes: bytes, encoding: .utf8), (1...124).contains(bytes.count) else { return nil }
        let storage = Database.Storage.named(text)
        // Only the spelling this server writes, so two names never mean one store.
        return databaseName(for: storage) == name ? storage : nil
    }

    /// The change one entry of the changes feed brings, or `nil` for a document that is not a value, such as a
    /// design document.
    static func change(from result: ChangesPage.Result, in storage: Database.Storage) -> Database.Change? {
        guard let separator = result.id.firstIndex(of: ":"), !result.id.hasPrefix("_") else { return nil }
        let type = result.doc?.type ?? String(result.id[..<separator])
        let key = result.doc?.key ?? String(result.id[result.id.index(after: separator)...])
        if result.deleted == true || result.doc?.deleted == true {
            return .remove(type: type, key: key, store: storage)
        }
        guard let doc = result.doc, let json = doc.json else { return nil }
        return .insert(type: type, key: key, store: storage, json: Data(json.utf8), tag: doc.rev.map { Data($0.utf8) })
    }

    /// One value as a CouchDB document.
    struct Document: Codable {
        var id: String
        var rev: String?
        var deleted: Bool?
        var type: String?
        var key: String?
        var json: String?

        enum CodingKeys: String, CodingKey {
            case id = "_id", rev = "_rev", deleted = "_deleted", type, key, json
        }
    }

    /// One page of a database's changes feed.
    struct ChangesPage: Decodable {
        struct Result: Decodable {
            var id: String
            var deleted: Bool?
            var doc: Document?
        }

        var results: [Result]
        var lastSeq: Position
        /// How many changes come after this page, which CouchDB 2 and later report.
        var pending: Int?

        enum CodingKeys: String, CodingKey {
            case results, lastSeq = "last_seq", pending
        }
    }

    /// A sequence in the changes feed: text in CouchDB 2 and later, a number before.
    struct Position: Decodable {
        var text: String

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            text = try (try? container.decode(String.self)) ?? String(container.decode(Int.self))
        }
    }

    /// One document's answer to a bulk upload: its new revision, or an error such as `conflict`.
    struct BulkResult: Decodable {
        var id: String
        var rev: String?
        var error: String?
    }

    /// A server's answer.
    struct Response {
        var data: Data
        var status: Int

        /// Throws unless the status is a success.
        func check() throws {
            guard !(200..<300).contains(status) else { return }
            throw URLError(.badServerResponse, userInfo: [
                NSLocalizedDescriptionKey: "CouchDB answered \(status): \(String(decoding: data, as: UTF8.self))",
            ])
        }
    }
}

private extension Database.Change {
    /// The row this change inserts or removes.
    var row: Database.Row {
        switch self {
        case .insert(let row), .remove(let row): row
        }
    }
}
