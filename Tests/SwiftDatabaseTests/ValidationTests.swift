import Foundation
@testable import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// A server's `validate(roundTripsIn:)` and `validate(_:against:using:)`: snapshots sent through its entities and compared.
struct ValidationTests {
    // The database pairs Specimen.badges with Badge.specimens. Badge.replacement is a one-sided reference.
    enum Mood: String, Codable, CaseIterable { case calm, busy }

    struct Detail: Codable, Hashable {
        var label: String
        var weight: Double
    }

    struct Specimen: Codable, Identifiable {
        var id: String
        var text: String
        var count: Int
        var big: Int64
        var ratio: Double
        var price: Decimal
        var created: Date
        var flag: Bool
        var key: UUID
        var link: URL
        var bytes: Data
        var note: String?
        var words: [String]
        var labels: Set<String>
        var scores: [String: Int]
        var layers: [Int: String]
        var mood: Mood
        var detail: Detail
        @Asset var attachment: Data? = nil
        @References var badges: References<Badge>
    }

    struct Badge: Codable, Identifiable {
        var id: Int
        var name: String
        @References(from: \Specimen.badges) var specimens: References<Specimen>
        @Reference var replacement: Reference<Badge>
    }

    let types: [any Codable.Type] = [Specimen.self, Badge.self]

    /// The lines of the validation error `database.validate()` throws, or none when it throws nothing.
    func disagreements(_ database: Database<some SyncableServer>) -> [String] {
        do {
            try database.validate()
            return []
        } catch .validation(let lines) {
            return lines
        } catch {
            Issue.record(error)
            return []
        }
    }

    @Test func aServerKeepingSnapshotsAsTheyAreAgrees() throws {
        // Sets decode in any order and every sample goes through the app's types twice, so this checks that nothing the
        // app cannot see counts.
        #expect(disagreements(try LocalDatabase(for: types, file: nil)).isEmpty)
    }

    @Test func theSamplesCoverEveryShapeAndReference() throws {
        let server = RecordingServer()
        #expect(disagreements(try Database(for: types, server: server, file: nil)).isEmpty)
        let snapshots: [Database<RecordingServer>.Snapshot] = server.recorder.snapshots.withLock { $0 }
        let texts: [String] = snapshots.compactMap { $0.json.map { String(decoding: $0, as: UTF8.self) } }

        // Every type, in both zones, each sample at its own address.
        #expect(Set(snapshots.map(\.id.type)) == ["Specimen", "Badge", "Reference"])
        #expect(Set(snapshots.map(\.id.zone)) == [nil, "Sample"])
        #expect(Set(snapshots.map(\.id)).count == snapshots.count)

        // The values most likely to change on the way.
        let specimens: [JSONRepresentation] = snapshots.filter { $0.id.type == "Specimen" }.compactMap { $0.json.flatMap(JSONRepresentation.init(data:)) }
        #expect(specimens.contains { $0["text"] == .string("Zoe\u{0308}") && $0["text"]?.text.utf8.count == 7 })
        #expect(specimens.contains { $0["big"] == .number("9223372036854775807") })
        #expect(specimens.contains { $0["created"] == .number("786543210.1234567") })
        #expect(specimens.contains { $0["price"] == .number("12345678901234567890.123456789") })
        #expect(specimens.contains { $0["note"] == nil })
        #expect(specimens.contains { $0["words"] == .array([]) })
        // An `Int` key is sampled as the text of a number, which `[Int: String]` can read.
        let layerKeys: [[String]] = specimens.compactMap { if case .object(let pairs)? = $0["layers"] { pairs.map(\.key) } else { nil } }
        #expect(layerKeys.contains { !$0.isEmpty } && layerKeys.joined().allSatisfy { Int($0) != nil })
        #expect(specimens.contains { $0["attachment"]?.description.contains(".asset") == true })

        // A relationship's reference names both properties, and a one-sided reference names none at its target.
        #expect(texts.contains { $0.contains(#""path":"badges""#) && $0.contains(#""path":"specimens""#) })
        #expect(texts.contains { $0.contains(#""path":"replacement""#) && !$0.contains(#""target":{"id":"2","path""#) })
    }

    @Test func aServerKeepingDatesToTheMillisecondIsReported() throws {
        let lines = disagreements(try Database(for: types, server: MillisecondServer(), file: nil))
        #expect(lines.contains(#"{"id":"sample0","type":"Specimen"} ~ $.created: 786543210.1234567 → 786543210.123"#))
        #expect(!lines.isEmpty && lines.allSatisfy { $0.contains("$.created") })
    }

    @Test func aServerRecomposingUnicodeIsReported() throws {
        let lines = disagreements(try Database(for: types, server: PrecomposingServer(), file: nil))
        let expected: String = #"{"id":"sample2","type":"Specimen"} ~ $.text: "Zoe\#u{0308}" → "Zo\#u{00EB}""#
        #expect(lines.contains { $0.utf8.elementsEqual(expected.utf8) })
    }

    @Test func aServerFoldingReferencesIntoTheirHoldersAgrees() throws {
        #expect(disagreements(try Database(for: types, server: FoldingServer(keepsOneSided: true), file: nil)).isEmpty)
    }

    @Test func aReferenceThatDoesNotComeBackIsReported() throws {
        let lines = disagreements(try Database(for: types, server: FoldingServer(keepsOneSided: false), file: nil))
        // Badge.replacement's reference, in each zone.
        #expect(lines.count == 2)
        #expect(lines.allSatisfy { $0.contains(#""type":"Reference""#) && $0.hasSuffix(" did not come back") })
    }

    @Test func theSamplesCoverEachEnumCaseAndIntKey() throws {
        // Drawing.mood and .shape list their cases, and Drawing.layers is keyed by Int, so each sample takes the next
        // case and keys that read as numbers.
        let server = RecordingServer()
        #expect(disagreements(try Database(for: [StoredShapeTests.Drawing.self], server: server, file: nil)).isEmpty)
        let samples: [JSONRepresentation] = server.recorder.snapshots.withLock { $0 }.compactMap { $0.json.flatMap(JSONRepresentation.init(data:)) }
        #expect(samples.contains { $0["title"] == .string("Zoe\u{0308}") })
        #expect(samples.contains { $0["mood"] == .string("calm") } && samples.contains { $0["mood"] == .string("busy") })
        #expect(samples.contains { $0["shape"]?["circle"] != nil } && samples.contains { $0["shape"]?["square"] != nil })
        #expect(samples.allSatisfy { sample in
            guard case .object(let layers)? = sample["layers"] else { return false }
            return layers.allSatisfy { Int($0.key) != nil }
        })
    }

    @Test func aServerWhoseDecodeThrowsIsReportedOnce() throws {
        let lines = disagreements(try Database(for: types, server: FailingServer(), file: nil))
        #expect(lines == ["decode(_:using:) threw \(FailingServer.Failure())"])
    }

    @Test func aSendChecksTheEntitiesItReallyMakes() throws {
        let database = try Database(for: Note.self, server: PrecomposingServer(), file: nil)
        try database.transaction { batch in
            batch.insert(Note(id: "n1", title: "Zoe\u{0308}"))
            batch.insert(Note(id: "n2", title: "Plain"))
        }
        let server = PrecomposingServer(), session = Database<PrecomposingServer>.Session(database: database)
        let pending: [Database<PrecomposingServer>.Snapshot] = try session.pending()
        let entities: [Database<PrecomposingServer>.Snapshot] = try server.encode(pending, using: session.schemas)

        // Only the decomposed title changes on the way.
        let expected: String = #"{"id":"n1","type":"Note"} ~ $.title: "Zoe\#u{0308}" → "Zo\#u{00EB}""#
        #expect {
            try server.validate(entities, against: pending, using: session)
        } throws: { error in
            guard case DatabaseError.validation(let lines) = error else { return false }
            return lines.count == 1 && lines[0].utf8.elementsEqual(expected.utf8)
        }
        #expect(throws: Never.self) { try server.validate(entities.filter { $0.id.id == "n2" }, against: pending.filter { $0.id.id == "n2" }, using: session) }
    }

    @Test func aServerThatValidatesItsOwnWayIsCalled() throws {
        // Its entities would fail the default, so only its own validate lets this pass.
        #expect(disagreements(try Database(for: types, server: TrustingServer(), file: nil)).isEmpty)
    }
}

/// What `RecordingServer` was asked to encode.
private final class Recorder: Sendable {
    let snapshots = Mutex<[Database<RecordingServer>.Snapshot]>([])
}

/// Keeps snapshots as they are, and records them.
private struct RecordingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    let recorder = Recorder()

    func encode(_ snapshots: [Database<RecordingServer>.Snapshot], using schemas: [String: JSONSchema]) throws -> [Database<RecordingServer>.Snapshot] {
        recorder.snapshots.withLock { $0 += snapshots }
        return snapshots
    }
}

/// Keeps a `created` date to the millisecond, as CloudKit keeps a `Date`.
private struct MillisecondServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil

    func encode(_ snapshots: [Database<MillisecondServer>.Snapshot], using schemas: [String: JSONSchema]) throws -> [Database<MillisecondServer>.Snapshot] {
        snapshots.map { snapshot in
            guard let json = snapshot.json.flatMap(JSONRepresentation.init(data:)), case .object(let object) = json else { return snapshot }
            let rounded: JSONRepresentation = .object(object.map { pair in
                guard pair.key == "created", case .number(let text) = pair.value, let seconds = Double(text) else { return pair }
                return (key: pair.key, value: .number(String((seconds * 1000).rounded() / 1000)))
            })
            return Database.Snapshot(id: snapshot.id, json: Data(rounded.text.utf8), tag: snapshot.tag)
        }
    }
}

/// Keeps text precomposed, as a server that normalizes Unicode does.
private struct PrecomposingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil

    func encode(_ snapshots: [Database<PrecomposingServer>.Snapshot], using schemas: [String: JSONSchema]) throws -> [Database<PrecomposingServer>.Snapshot] {
        snapshots.map { snapshot in
            let text: String? = snapshot.json.map { String(decoding: $0, as: UTF8.self).precomposedStringWithCanonicalMapping }
            return Database.Snapshot(id: snapshot.id, json: text.map { Data($0.utf8) }, tag: snapshot.tag)
        }
    }
}

/// Folds each reference into its holder's record, keyed by the holder's property, as a server presenting
/// relationships as fields does, and leaves out one-sided references unless `keepsOneSided`.
private struct FoldingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil
    typealias Snapshot = Database<FoldingServer>.Snapshot

    /// A value's record, with its references.
    struct Record: Sendable {
        let id: Snapshot.ID
        let json: Data
        var references: [String: [Folded]] = [:]
    }

    /// A reference snapshot's JSON, which the record keeps without its source.
    struct Folded: Codable, Sendable {
        struct Path: Codable, Sendable {
            var type: String
            var path: String?
            var id: String
        }

        var id: UUID
        var source: Path?
        var target: Path
        var timestamp: JSONRepresentation
    }

    let keepsOneSided: Bool

    func encode(_ snapshots: [Snapshot], using schemas: [String: JSONSchema]) throws -> [Record] {
        var records: [Record] = snapshots.filter { $0.id.type != "Reference" }.map { Record(id: $0.id, json: $0.json!) }
        for snapshot in snapshots where snapshot.id.type == "Reference" {
            var folded: Folded = try JSONDecoder().decode(Folded.self, from: snapshot.json!)
            guard let source = folded.source, let path = source.path, keepsOneSided || folded.target.path != nil else { continue }
            let index: Int = try #require(records.firstIndex { $0.id.type == source.type && $0.id.id.text == source.id && $0.id.zone == snapshot.id.zone })
            folded.source = nil
            records[index].references[path, default: []].append(folded)
        }
        return records
    }

    func decode(_ entities: [Record], using schemas: [String: JSONSchema]) throws -> [Snapshot] {
        var snapshots: [Snapshot] = []
        for record in entities {
            snapshots.append(Snapshot(id: record.id, json: record.json, tag: nil))
            for (path, references) in record.references {
                for var folded in references {
                    folded.source = Folded.Path(type: record.id.type, path: path, id: record.id.id.text)
                    snapshots.append(Snapshot(id: Snapshot.ID(type: "Reference", id: folded.id, zone: record.id.zone),
                                              json: try JSONEncoder().encode(folded), tag: nil))
                }
            }
        }
        return snapshots
    }
}

/// Cannot read its own entities.
private struct FailingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil

    struct Failure: Error, Codable, Hashable {}

    func decode(_ entities: [Database<FailingServer>.Snapshot], using schemas: [String: JSONSchema]) throws -> [Database<FailingServer>.Snapshot] {
        throw Failure()
    }
}

/// Loses every value on the way, but checks itself another way.
private struct TrustingServer: SyncableServer {
    typealias Zone = String?
    static let defaultZone: String? = nil

    func encode(_ snapshots: [Database<TrustingServer>.Snapshot], using schemas: [String: JSONSchema]) throws -> [Database<TrustingServer>.Snapshot] {
        []
    }

    func validate(roundTripsIn session: Database<TrustingServer>.Session) throws {}
}
