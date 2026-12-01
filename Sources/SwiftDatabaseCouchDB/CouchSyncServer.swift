public import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
public import SwiftDatabase
import Versioning

/// Syncs a `Database` with a CouchDB server over its HTTP API, with one CouchDB database per zone.
///
/// The default zone is the CouchDB database `swiftdb_default`, and each named zone is `swiftdb-` followed by its
/// name in lowercase base32, since CouchDB names allow only lowercase letters, digits and a few symbols. Each value is
/// one document with the id `<type>:<id as JSON>` and its JSON as text in a `json` field. A document's `_rev` is its
/// tag, so CouchDB refuses an upload made against an older revision.
///
/// Each zone's feed position is a token saved under its database's name, so removing a zone's CouchDB database, such
/// as with `remove(zone:)`, removes that zone on every device at its next sync.
public struct CouchSyncServer: SyncableServer {
    public typealias Zone = String?
    /// Where one CouchDB database's changes feed left off, saved under the database's name.
    public typealias Token = String

    let url: URL
    let authorization: String

    /// A server at `url`, such as `http://localhost:5984`, signed in with `username` and `password`.
    public init(url: URL, username: String, password: String) {
        self.url = url
        authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }

    /// Every zone with a database on the server.
    public var allZones: Set<String?> {
        get async throws { Set(try await databaseNames().compactMap(Self.zone(named:))) }
    }

    /// The name of every database on the server.
    private func databaseNames() async throws -> [String] {
        let response = try await request("GET", "_all_dbs")
        try response.check()
        return try JSONDecoder().decode([String].self, from: response.data)
    }

    /// Removes each zone whose database was deleted, then fetches every zone's changes feed since its saved token,
    /// a page at a time, each saved with the sequence that ends it.
    ///
    /// A zone whose database was ever fetched or created here has a token, so a token without a listed database is
    /// a zone deleted on the server.
    public func fetchChanges(into session: Database<Self>.Session) async throws {
        let names = try await databaseNames()
        let gone = try session.tokens().keys.filter { !names.contains($0) }
        if !gone.isEmpty {
            try session.transaction { batch in
                for name in gone {
                    if let zone = Self.zone(named: name) { batch.delete(zone: zone) }
                    batch.save(token: nil, for: name)
                }
            }
        }
        for name in names.sorted() {
            guard let zone = Self.zone(named: name) else { continue }
            var since = try session.token(for: name) ?? "0"
            while true {
                let response = try await request("GET", name, "_changes", query: [
                    URLQueryItem(name: "include_docs", value: "true"),
                    URLQueryItem(name: "since", value: since),
                    URLQueryItem(name: "limit", value: String(Self.batchLimit)),
                ])
                // Removed since it was listed: the next sync removes it.
                if response.status == 404 { break }
                try response.check()
                let changes = try JSONDecoder().decode(ChangesPage.self, from: response.data)
                since = changes.lastSeq.text
                let rows = changes.results.compactMap { Self.row(from: $0, in: zone) }
                try session.transaction { [since] batch in
                    for row in rows { batch.merge(row: row) }
                    batch.save(token: since, for: name)
                }
                guard changes.pending ?? (changes.results.count < Self.batchLimit ? 0 : 1) > 0 else { break }
            }
        }
    }

    /// Creates each zone's database when needed, uploads its pending rows in bulk requests of at most 500
    /// documents, and gives a zone created here a token, so it is removed if its database is deleted later.
    ///
    /// A document whose revision changed on the server is refused by CouchDB and left out, so the next fetch merges
    /// it. A removal of something the server never had is rebased without a request.
    public func sendChanges(from session: Database<Self>.Session) async throws {
        let rows = try session.pending()
        guard !rows.isEmpty else { return }
        for (zone, rows) in Dictionary(grouping: rows, by: \.id.zone).sorted(by: { ($0.key ?? "") < ($1.key ?? "") }) {
            let name = Self.databaseName(for: zone)
            let created = try await request("PUT", name)
            // 412: it already exists.
            if created.status != 412 { try created.check() }
            if try session.token(for: name) == nil {
                // Its feed starts from the beginning, so its first fetch also brings what other devices saved.
                try session.transaction { $0.save(token: "0", for: name) }
            }
            var start = rows.startIndex
            while start < rows.endIndex {
                let end = min(start + Self.batchLimit, rows.endIndex)
                let accepted = try await upload(rows[start..<end], to: name)
                try session.transaction { batch in
                    for row in accepted { batch.rebase(row: row) }
                }
                start = end
            }
        }
    }

    /// Deletes `zone`'s database, or the default zone's when `nil`, which removes the zone on every device at its
    /// next sync.
    public func remove(zone: String?) async throws {
        let response = try await request("DELETE", Self.databaseName(for: zone))
        if response.status != 404 { try response.check() }
    }

    /// Uploads `rows` to the database `name`, and returns those CouchDB accepted, each with its new revision as tag.
    func upload(_ rows: ArraySlice<Database<Self>.Row>, to name: String) async throws -> [Database<Self>.Row] {
        var accepted: [Database<Self>.Row] = [], docs: [Document] = [], sent: [String: Database<Self>.Row] = [:]
        for row in rows {
            let id = Self.documentID(for: row.id)
            let rev = row.tag.map { String(decoding: $0, as: UTF8.self) }
            if let json = row.json {
                docs.append(Document(id: id, rev: rev, json: String(decoding: json, as: UTF8.self)))
            } else if let rev {
                docs.append(Document(id: id, rev: rev, deleted: true))
            } else {
                accepted.append(row)
                continue
            }
            sent[id] = row
        }
        if !docs.isEmpty {
            let response = try await request("POST", name, "_bulk_docs", body: try JSONEncoder().encode(["docs": docs]))
            try response.check()
            for result in try JSONDecoder().decode([BulkResult].self, from: response.data) {
                guard result.error == nil, let rev = result.rev, let row = sent[result.id] else { continue }
                accepted.append(Database<Self>.Row(id: row.id, json: row.json, tag: Data(rev.utf8)))
            }
        }
        return accepted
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

    /// `zone`'s database name, or the default zone's when `nil`.
    ///
    /// A 124-byte name becomes 199 base32 digits, so a zone name of up to 124 UTF-8 bytes fits CouchDB's
    /// 238-character limit.
    static func databaseName(for zone: String?) -> String {
        guard let zone else { return prefix + "_default" }
        var text: [UInt8] = [], buffer = 0, bits = 0
        for byte in zone.utf8 {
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

    /// The zone whose database is `name`, `.some(nil)` for the default zone, or `nil` for a database this server
    /// does not use.
    static func zone(named name: String) -> String?? {
        if name == prefix + "_default" { return .some(nil) }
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
        guard let zone = String(bytes: bytes, encoding: .utf8), (1...124).contains(bytes.count) else { return nil }
        // Only the spelling this server writes, so two names never mean one zone.
        return databaseName(for: zone) == name ? .some(zone) : nil
    }

    /// The document id for `id`: `<type>:<id as JSON>`, with sorted keys.
    static func documentID(for id: Database<Self>.Row.ID) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(id.id)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        return "\(id.type):\(json)"
    }

    /// The row one entry of `zone`'s changes feed brings, or `nil` for a document that is not a value, such as a
    /// design document.
    static func row(from result: ChangesPage.Result, in zone: String?) -> Database<Self>.Row? {
        guard !result.id.hasPrefix("_"), let separator = result.id.firstIndex(of: ":"),
              let id = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(result.id[result.id.index(after: separator)...].utf8))
        else { return nil }
        let identifier = Database<Self>.Row.ID(type: String(result.id[..<separator]), id: id, zone: zone)
        if result.deleted == true || result.doc?.deleted == true {
            return Database<Self>.Row(id: identifier, json: nil, tag: nil)
        }
        guard let doc = result.doc, let json = doc.json else { return nil }
        return Database<Self>.Row(id: identifier, json: Data(json.utf8), tag: doc.rev.map { Data($0.utf8) })
    }

    /// One value as a CouchDB document.
    struct Document: Codable {
        var id: String
        var rev: String?
        var deleted: Bool?
        var json: String?

        enum CodingKeys: String, CodingKey {
            case id = "_id", rev = "_rev", deleted = "_deleted", json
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
