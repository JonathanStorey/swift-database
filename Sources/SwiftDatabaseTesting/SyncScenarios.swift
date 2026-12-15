import Foundation
import SwiftDatabase

/// Plays each `SyncScenario` on two devices whose servers `harness` makes, and reports what each device got wrong.
///
/// Every scenario opens new databases in memory, registers the kit's own types, and works in a zone named for it,
/// such as `insert`, so scenarios sharing one live service never meet. The round trips register `types` instead, or
/// the kit's own types when there are none.
///
/// ```swift
/// @Test(arguments: SyncScenarios<TestServer.Cloud>.supported)
/// func syncs(_ scenario: SyncScenario) async throws {
///     try await SyncScenarios(TestServer.Cloud(), types: [Note.self, Tag.self]).run(scenario)
/// }
/// ```
public struct SyncScenarios<Harness: SyncHarness>: Sendable {
    typealias Device = Database<Harness.Server>

    /// The cloud every device syncs with.
    let harness: Harness
    /// The app's types, which the round trips save.
    ///
    /// A metatype never changes, so sharing them is safe, though Swift cannot prove it for a protocol's metatypes.
    nonisolated(unsafe) let types: [any Codable.Type]

    /// Scenarios that sync through `harness`, with round trips of `types`, such as every type the app registers.
    public init(_ harness: Harness, types: [any Codable.Type] = []) {
        self.harness = harness
        self.types = types
    }

    /// Every scenario whose faults the harness can bring about, in the order `SyncScenario` lists them.
    public static var supported: [SyncScenario] {
        SyncScenario.allCases.filter { $0.faults.allSatisfy(Harness.supports) }
    }

    /// Plays `scenario`, then checks what every device holds.
    ///
    /// - Throws: `SyncScenarioFailure` with a line for each problem, or with the error a step threw, such as a sync.
    ///   A scenario needing a fault the harness cannot bring about throws too, so leave it out with `supported`.
    public func run(_ scenario: SyncScenario) async throws(SyncScenarioFailure) {
        let missing: [SyncFault] = scenario.faults.filter { !Harness.supports($0) }
        guard missing.isEmpty else {
            throw SyncScenarioFailure(scenario, lines: missing.map { "\(Harness.self) cannot bring about \($0)" })
        }
        let lines: [String]
        do { lines = try await play(scenario) } catch let failure as SyncScenarioFailure {
            throw SyncScenarioFailure(scenario, lines: failure.lines)
        } catch {
            throw SyncScenarioFailure(scenario, lines: ["threw \(error)"])
        }
        guard lines.isEmpty else { throw SyncScenarioFailure(scenario, lines: lines) }
    }

    /// Plays `scenario` and returns a line for each problem found.
    private func play(_ scenario: SyncScenario) async throws -> [String] {
        let zone = Zone(scenario.rawValue)
        let models: [any Codable.Type] = [Note.self, Folder.self, Photo.self]
        var problems: [String] = []

        // MARK: Steps

        /// A new device, signed in to the harness's account, with nothing saved.
        func device(_ types: [any Codable.Type] = models) throws -> Device {
            try Device(for: types, server: harness.makeServer(), file: nil)
        }
        /// Syncs `device`, naming it in the error it throws.
        func sync(_ device: Device, _ name: String) async throws {
            do { try await device.sync() } catch {
                throw SyncScenarioFailure(lines: ["\(name)'s sync threw \(error)"])
            }
        }
        /// Brings about `fault`, for `device` when it is a device's.
        func apply(_ fault: SyncFault, to device: Device) async throws {
            try await harness.apply(fault, to: device.server)
        }
        /// Saves `body`'s changes on `device`.
        func change(_ device: Device, _ body: (inout Device.Batch) throws -> Void) throws {
            try device.transaction { batch in try body(&batch) }
        }
        /// Inserts note `id` on A, then syncs A and B, so both start with it.
        func share(_ note: Note, from a: Device, to b: Device) async throws {
            try change(a) { $0.insert(note, in: zone) }
            try await sync(a, "A")
            try await sync(b, "B")
        }
        /// The note `id` on `device`, or `nil` when it has none.
        func note(_ id: String, on device: Device) throws -> Note? {
            try device.fetch(Note.self, id: id, in: zone)
        }
        /// Edits note `id` on `device` as `body` says, by fetching it and inserting the edited copy, or does nothing
        /// when `device` has none.
        func edit(_ device: Device, note id: String, _ body: (inout Note) -> Void) throws {
            guard var value: Note = try note(id, on: device) else { return }
            body(&value)
            try change(device) { $0.insert(value, in: zone) }
        }

        // MARK: Checks

        /// Records `line` unless `condition` holds.
        func expect(_ condition: Bool, _ line: @autoclosure () -> String) {
            if !condition { problems.append(line()) }
        }
        /// Expects `device` to hold note `id` with `title`, and `body` when given, or no note when `title` is `nil`.
        func expect(_ name: String, _ device: Device, note id: String, title: String?, body: String? = nil) throws {
            let found: Note? = try note(id, on: device)
            switch (found, title) {
            case (nil, nil):
                break
            case (let found?, nil):
                problems.append("\(name) still has Note \"\(id)\", titled \"\(found.title)\"")
            case (nil, let title?):
                problems.append("\(name) has no Note \"\(id)\", expected one titled \"\(title)\"")
            case (let found?, let title?):
                expect(found.title == title, "\(name)'s Note \"\(id)\" is titled \"\(found.title)\", expected \"\(title)\"")
                if let body {
                    expect(found.body == body, "\(name)'s Note \"\(id)\" has body \"\(found.body)\", expected \"\(body)\"")
                }
            }
        }
        /// Expects every device to have nothing left to send.
        func expectSettled(_ devices: [(name: String, device: Device)]) throws {
            for (name, device) in devices {
                let pending: [Device.Snapshot] = try device.pending()
                expect(pending.isEmpty, "\(name) has \(pending.count) changes left to send: \(pending.map(\.id.text).sorted().joined(separator: ", "))")
            }
        }

        switch scenario {
        case .insert:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Hello", body: "World"), from: a, to: b)
            try expect("B", b, note: "1", title: "Hello", body: "World")
            try expectSettled([("A", a), ("B", b)])

        case .edit:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Hello"), from: a, to: b)
            try edit(a, note: "1") { $0.title = "Edited" }
            try await sync(a, "A")
            try await sync(b, "B")
            try expect("B", b, note: "1", title: "Edited")
            try expectSettled([("A", a), ("B", b)])

        case .editsToDifferentKeys:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Title", body: "Body"), from: a, to: b)
            try edit(a, note: "1") { $0.title = "A's title" }
            try edit(b, note: "1") { $0.body = "B's body" }
            try await sync(a, "A")
            try await sync(b, "B")
            try await sync(a, "A")
            for (name, device) in [("A", a), ("B", b)] {
                try expect(name, device, note: "1", title: "A's title", body: "B's body")
            }
            try expectSettled([("A", a), ("B", b)])

        case .laterEditWins:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Title"), from: a, to: b)
            // A edits first and syncs first, then B's later edit wins on both.
            try edit(a, note: "1") { $0.title = "A, earlier" }
            try await Task.sleep(for: .milliseconds(20))
            try edit(b, note: "1") { $0.title = "B, later" }
            try await sync(a, "A")
            try await sync(b, "B")
            try await sync(a, "A")
            for (name, device) in [("A", a), ("B", b)] {
                try expect(name, device, note: "1", title: "B, later")
            }
            // A edits first again, but B syncs first, and B's later edit still wins on both.
            try edit(a, note: "1") { $0.title = "A, earlier again" }
            try await Task.sleep(for: .milliseconds(20))
            try edit(b, note: "1") { $0.title = "B, later again" }
            try await sync(b, "B")
            try await sync(a, "A")
            try await sync(b, "B")
            for (name, device) in [("A", a), ("B", b)] {
                try expect(name, device, note: "1", title: "B, later again")
            }
            try expectSettled([("A", a), ("B", b)])

        case .delete:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Doomed"), from: a, to: b)
            try change(a) { $0.delete(Note.self, id: "1", in: zone) }
            try await sync(a, "A")
            try await sync(b, "B")
            try expect("B", b, note: "1", title: nil)
            try expectSettled([("A", a), ("B", b)])

        case .editAgainstDelete:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Title"), from: a, to: b)
            try change(a) { $0.delete(Note.self, id: "1", in: zone) }
            try edit(b, note: "1") { $0.title = "Edited" }
            try await sync(a, "A")
            try await sync(b, "B")
            try await sync(a, "A")
            let (onA, onB) = (try note("1", on: a)?.title, try note("1", on: b)?.title)
            expect(onA == onB, "A ended with \(onA.map { "Note \"1\" titled \"\($0)\"" } ?? "no Note \"1\""), B with \(onB.map { "Note \"1\" titled \"\($0)\"" } ?? "no Note \"1\"")")
            try expectSettled([("A", a), ("B", b)])

        case .deleteZone:
            let (a, b) = (try device(), try device())
            try change(a) { batch in
                for id in ["1", "2", "3"] { batch.insert(Note(id: id, title: "In the zone"), in: zone) }
            }
            try await sync(a, "A")
            try await sync(b, "B")
            try change(a) { $0.delete(zone: zone) }
            try await sync(a, "A")
            try await sync(b, "B")
            for id in ["1", "2", "3"] { try expect("B", b, note: id, title: nil) }
            try expectSettled([("A", a), ("B", b)])

        case .asset:
            let (a, b) = (try device(), try device())
            let first = Data((0..<1_000).map { UInt8($0 % 251) }), second = Data("A new picture".utf8)
            try change(a) { $0.insert(Photo(id: "1", image: first), in: zone) }
            try await sync(a, "A")
            try await sync(b, "B")
            var image: Data? = try b.fetch(Photo.self, id: "1", in: zone)?.image
            expect(image == first, "B's Photo \"1\" has \(image.map { "\($0.count) other bytes" } ?? "no file"), expected A's \(first.count) bytes")
            try change(a) { $0.insert(Photo(id: "1", image: second), in: zone) }
            try await sync(a, "A")
            try await sync(b, "B")
            image = try b.fetch(Photo.self, id: "1", in: zone)?.image
            expect(image == second, "B's Photo \"1\" kept \(image.map { "\($0.count) other bytes" } ?? "no file") after A replaced its file")
            try expectSettled([("A", a), ("B", b)])

        case .bulk:
            let (a, b) = (try device(), try device())
            let ids: [String] = (0..<300).map(String.init)
            try change(a) { batch in
                for id in ids { batch.insert(Note(id: id, title: "Note \(id)"), in: zone) }
            }
            try await sync(a, "A")
            try await sync(b, "B")
            let missing: [String] = try ids.filter { try note($0, on: b) == nil }
            expect(missing.isEmpty, "B is missing \(missing.count) of \(ids.count) notes, such as \"\(missing.first ?? "")\"")
            try expectSettled([("A", a), ("B", b)])

        case .addReference, .removeReference, .deleteFollowsRule:
            let (a, b) = (try device(), try device())
            try change(a) { try $0.insert(Note(id: "1", title: "Filed"), into: Folder(id: "f", name: "Folder").notes, in: zone) }
            try await sync(a, "A")
            try await sync(b, "B")
            // What B's folder holds and which folder B's note is in, `nil` when B has no such folder or note.
            var notes: [String]? = try b.fetch(Folder.self, id: "f", in: zone) == nil ? nil : b.fetch(\Folder.notes, of: "f", in: zone).map(\.id)
            var folder: String?? = try note("1", on: b) == nil ? nil : .some(b.fetch(\Note.folder, of: "1", in: zone)?.id)
            expect(notes == ["1"], "B's Folder \"f\" holds \(notes.map { "\($0)" } ?? "nothing, since B has no folder"), expected [\"1\"]")
            expect(folder == "f", "B's Note \"1\" is in \(folder.map { $0 ?? "no folder" } ?? "nothing, since B has no note"), expected \"f\"")
            if scenario == .removeReference {
                try change(a) { $0.remove(id: "1", from: "f", at: \Folder.notes, in: zone) }
                try await sync(a, "A")
                try await sync(b, "B")
                notes = try b.fetch(Folder.self, id: "f", in: zone) == nil ? nil : b.fetch(\Folder.notes, of: "f", in: zone).map(\.id)
                folder = try note("1", on: b) == nil ? nil : .some(b.fetch(\Note.folder, of: "1", in: zone)?.id)
                expect(notes == [], "B's Folder \"f\" holds \(notes.map { "\($0)" } ?? "nothing, since B has no folder") after A removed its note")
                expect(folder == .some(nil), "B's Note \"1\" is in \(folder.map { $0 ?? "no folder" } ?? "nothing, since B has no note") after A removed it from its folder")
            } else if scenario == .deleteFollowsRule {
                try change(a) { $0.delete(Folder.self, id: "f", in: zone) }
                try await sync(a, "A")
                try await sync(b, "B")
                expect(try b.fetch(Folder.self, id: "f", in: zone) == nil, "B still has Folder \"f\" after A deleted it")
                try expect("B", b, note: "1", title: nil)
            }
            try expectSettled([("A", a), ("B", b)])

        case .redelivery:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Once"), from: a, to: b)
            try await apply(.redeliver, to: b)
            try await sync(b, "B")
            try await sync(a, "A")
            for (name, device) in [("A", a), ("B", b)] {
                try expect(name, device, note: "1", title: "Once")
            }
            try expectSettled([("A", a), ("B", b)])
            // The token still works after the redelivery.
            try edit(a, note: "1") { $0.title = "Twice" }
            try await sync(a, "A")
            try await sync(b, "B")
            try expect("B", b, note: "1", title: "Twice")

        case .offlineEdits:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Online"), from: a, to: b)
            try await apply(.offline(true), to: a)
            try edit(a, note: "1") { $0.title = "Offline" }
            try change(a) { $0.insert(Note(id: "2", title: "Made offline"), in: zone) }
            let threw: Bool = (try? await a.sync()) == nil
            expect(threw, "A's sync did not throw while offline")
            try await apply(.offline(false), to: a)
            try await sync(a, "A")
            try await sync(b, "B")
            try expect("B", b, note: "1", title: "Offline")
            try expect("B", b, note: "2", title: "Made offline")
            try expectSettled([("A", a), ("B", b)])

        case .accountSwitch:
            let (a, b) = (try device(), try device())
            try await apply(.account("First"), to: a)
            try await apply(.account("First"), to: b)
            try await share(Note(id: "1", title: "First's"), from: a, to: b)
            try await apply(.account("Second"), to: a)
            try await sync(a, "A")
            try expect("A, signed in to Second,", a, note: "1", title: nil)
            try change(a) { $0.insert(Note(id: "2", title: "Second's"), in: zone) }
            try await sync(a, "A")
            try await sync(b, "B")
            try expect("B, signed in to First,", b, note: "2", title: nil)
            try await apply(.account("First"), to: a)
            try await sync(a, "A")
            try expect("A, back in First,", a, note: "1", title: "First's")
            try expect("A, back in First,", a, note: "2", title: nil)
            try expectSettled([("A", a), ("B", b)])

        case .signOut:
            let (a, b) = (try device(), try device())
            try await apply(.account("First"), to: a)
            try await apply(.account("First"), to: b)
            try await share(Note(id: "1", title: "Signed in"), from: a, to: b)
            try await apply(.account(nil), to: a)
            _ = try? await a.sync()
            try expect("A, signed out,", a, note: "1", title: nil)
            try change(a) { $0.insert(Note(id: "2", title: "Made signed out"), in: zone) }
            _ = try? await a.sync()
            try expect("A, signed out,", a, note: "2", title: "Made signed out")
            try await apply(.account("First"), to: a)
            try await sync(a, "A")
            try await sync(b, "B")
            try expect("A, signed in again,", a, note: "1", title: "Signed in")
            try expect("B", b, note: "2", title: "Made signed out")
            try expectSettled([("A", a), ("B", b)])

        case .purge:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Purged"), from: a, to: b)
            try await apply(.purge, to: a)
            try await sync(a, "A")
            try await sync(b, "B")
            try await sync(a, "A")
            let c = try device()
            try await sync(c, "C, a new device,")
            for (name, device) in [("A", a), ("B", b), ("C, a new device,", c)] {
                try expect(name, device, note: "1", title: nil)
            }
            try expectSettled([("A", a), ("B", b)])

        case .encryptedDataReset:
            let (a, b) = (try device(), try device())
            try await share(Note(id: "1", title: "Kept"), from: a, to: b)
            try await apply(.encryptedDataReset, to: a)
            try await sync(a, "A")
            try await sync(b, "B")
            try await sync(a, "A")
            let c = try device()
            try await sync(c, "C, a new device,")
            for (name, device) in [("A", a), ("B", b), ("C, a new device,", c)] {
                try expect(name, device, note: "1", title: "Kept")
            }
            try expectSettled([("A", a), ("B", b)])

        case .refusal:
            let (a, b) = (try device(), try device())
            try await apply(.refuseNextSave, to: a)
            try change(a) { $0.insert(Note(id: "1", title: "Refused"), in: zone) }
            try await sync(a, "A")
            let id = Device.Snapshot.ID(Note.self, id: "1", zone: zone)
            expect(try a.fetch(id: id)?.failure != nil, "A's Note \"1\" has no failure after the server refused it")
            try await sync(a, "A")
            try await sync(b, "B")
            try expect("B", b, note: "1", title: nil)
            try edit(a, note: "1") { $0.title = "Fixed" }
            try await sync(a, "A")
            try await sync(b, "B")
            expect(try a.fetch(id: id)?.failure == nil, "A's Note \"1\" kept its failure after it was edited and sent")
            try expect("B", b, note: "1", title: "Fixed")
            try expectSettled([("A", a), ("B", b)])

        case .roundTrip:
            let database = try device(types.isEmpty ? models : types)
            do { try database.validate() } catch {
                guard case .validation(let lines) = error else { throw error }
                problems += lines
            }

        case .roundTripThroughSync:
            let registered: [any Codable.Type] = types.isEmpty ? models : types
            let (a, b) = (try device(registered), try device(registered))
            let samples = try a.samples()
            problems += samples.lines
            // A zone another account shared exists only on its owner's server, so only the user's own zones go up.
            let sent: [Device.Snapshot] = samples.snapshots.filter { $0.id.zone.owner == nil }
            try change(a) { batch in
                for snapshot in sent { batch.insert(snapshot: snapshot) }
            }
            try await sync(a, "A")
            try await sync(b, "B")
            try await sync(a, "A")
            for (name, device) in [("A", a), ("B", b)] {
                let saved: [Device.Snapshot] = try sent.compactMap { try device.fetch(id: $0.id) }
                problems += device.disagreements(saved, against: sent).map { "\(name): \($0)" }
            }
            try expectSettled([("A", a), ("B", b)])
        }
        return problems
    }
}
