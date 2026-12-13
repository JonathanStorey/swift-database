import Foundation
import Versioning

extension Database {
    /// Runs the server's `validate(roundTripsIn:)`, such as from a test, so a server that changes values on their way
    /// to its entities fails before it syncs a real one.
    ///
    /// ```swift
    /// let database = try Database(for: Note.self, Tag.self, server: MyServer(), file: nil)
    /// #expect(throws: Never.self) { try database.validate() }
    /// ```
    ///
    /// - Throws: `DatabaseError.validation`, with one line for each disagreement, or the server's own error as
    ///   `DatabaseError.server`.
    public func validate() throws(Error) {
        do { try server.validate(roundTripsIn: Session(database: self)) } catch let error as DatabaseError { throw error } catch {
            throw .server(error)
        }
    }

    /// Samples of every registered type and their references, with a line for each type that has none, as the
    /// default `validate(roundTripsIn:)` sends them.
    ///
    /// They are built from each type's schema: six of each type, in the default zone, then again in a zone named
    /// `"Sample"` and in one another account shared. Their values are the ones that most often change on the way: empty,
    /// long and decomposed strings, `Int64.max` and `Int64.min`, `0.1`, dates below the millisecond, exact decimals,
    /// empty and full arrays, sets and dictionaries, `null` optionals, and a file for each asset. A property named
    /// `id`, and every property inside it, gets plain values instead, so each sample has its own address and a
    /// server's name rules never refuse it. A sample its type cannot decode is tried again with the properties it
    /// cannot read left out, for `defaults` and each `JSONDefaultable` type to fill, and is left out when that fails
    /// too, so each one is a value the app could write, and its JSON is what the app writes for it. Each reference that
    /// starts from a type then joins that type's first sample to the first sample of its target, or the first three
    /// when it holds many, as the app would.
    package func samples() throws(Error) -> (snapshots: [Snapshot], lines: [String]) {
        // The JSON the app writes for `json` decoded as `type`, with the value's id, or `nil` when `type` cannot
        // decode it or has no id that encodes.
        func written<T: Codable>(_ type: T.Type, _ json: JSONRepresentation) -> (json: JSONRepresentation, id: JSONRepresentation)? {
            guard let value: T = try? json.decode(type, defaults: Self.defaults), let written = try? JSONRepresentation(value),
                  let identifiable = value as? any Identifiable, let id = identifiable.id as? any Encodable,
                  let identifier = try? JSONRepresentation(id) else { return nil }
            return (written, identifier)
        }
        // `written(type, json)`, or when `type` cannot decode `json`, the same with properties other than `id` left out
        // until it can, last first, then each put back that still lets it, as `defaults` and each `JSONDefaultable`
        // type fill a missing key. So a sample whose enum placeholder is no case, or whose type stands in with its
        // default, still checks the rest.
        func filled<T: Codable>(_ type: T.Type, _ json: JSONRepresentation) -> (json: JSONRepresentation, id: JSONRepresentation)? {
            if let app = written(type, json) { return app }
            guard case .object(var object) = json else { return nil }
            var removed: [(key: String, value: JSONRepresentation)] = []
            while written(type, .object(object)) == nil {
                guard let last: Int = object.lastIndex(where: { $0.key != "id" }) else { return nil }
                removed.append(object.remove(at: last))
            }
            for property in removed.reversed() where written(type, .object(object + [property])) != nil {
                object.append(property)
            }
            return written(type, .object(object))
        }

        let zones: [Zone] = [.default, "Sample", Zone("Sample", owner: "Someone")]
        var snapshots: [Snapshot] = []
        var lines: [String] = []
        for zone in zones {
            // The ids of each type's samples, in order, so references can join them.
            var ids: [String: [JSONRepresentation]] = [:]
            for (name, schema) in schemas.sorted(by: { $0.key < $1.key }) {
                guard let type = types[name] else { continue }
                for index in 0..<6 {
                    var sample: JSONRepresentation = schema.sample(index)
                    if let keys = assetKeys[name], case .object(var object) = sample {
                        object.removeAll { keys.contains($0.key) }
                        if index % 2 == 0, let file = try? Data([UInt8(index), 0, 255]).writtenToTemporaryFile() {
                            object += keys.sorted().map { (key: $0, value: .string(file.absoluteString)) }
                        }
                        sample = .object(object)
                    }
                    guard let app = filled(type, sample), !(ids[name] ?? []).contains(app.id) else { continue }
                    ids[name, default: []].append(app.id)
                    snapshots.append(Snapshot(id: Snapshot.ID(type: name, id: app.id, zone: zone), json: Data(app.json.text.utf8), tag: nil))
                }
                if ids[name] == nil, zone == zones[0] {
                    lines.append("\(name) has no sample it can decode, so it was not checked")
                }
            }
            for (path, relationship) in relationships.sorted(by: { $0.key < $1.key }) where relationship.isSource {
                let holder: String = String(path.prefix(while: { $0 != "." }))
                let name: String = String(path.drop(while: { $0 != "." }).dropFirst())
                guard let source = ids[holder]?.first else { continue }
                // Whether the property holds many, from its declaration, such as "Note.tags: References<Tag>".
                var isMany: Bool = false
                if case .object(let properties, _)? = schemas[holder] {
                    for property in properties {
                        for case .keyword("reference", let values) in property.value.annotations where values.first?.hasPrefix("\(holder).\(name): ") == true {
                            isMany = values.first?.contains(": References<") ?? false
                        }
                    }
                }
                let targets = (ids[relationship.target] ?? []).filter { relationship.target != holder || $0 != source }.prefix(isMany ? 3 : 1)
                for target in targets {
                    let reference = Relationship.Reference(source: .init(type: holder, path: name, id: source),
                                                           target: .init(type: relationship.target, path: relationship.inverse, id: target))
                    guard let json = try? JSONRepresentation(reference) else { continue }
                    snapshots.append(Snapshot(id: Snapshot.ID(Relationship.Reference.self, id: reference.id, zone: zone),
                                              json: Data(json.text.utf8), tag: nil))
                }
            }
        }
        return (snapshots, lines)
    }

    /// Every way `snapshots` changed on their way into `entities`, as `server` decodes them, one line each, or none
    /// when each comes back as it went, as `validate(_:against:using:)` describes.
    ///
    /// Each value is read as the app reads it, then encoded again with each set's elements in one order and each asset
    /// named for its bytes. A snapshot that does not come back, and one that comes back but was never sent, each have a
    /// line too.
    func disagreements(_ entities: [Server.Entity], against snapshots: [Snapshot], through server: Server) -> [String] {
        let received: [Snapshot]
        do { received = try server.decode(entities, using: serverSchemas) } catch {
            return ["decode(_:using:) threw \(error)"]
        }
        return disagreements(received, against: snapshots)
    }

    /// Every way `received` differs from `snapshots`, one line each, as `disagreements(_:against:through:)` compares
    /// them once the server decoded its entities, such as to compare what another device saved after a sync.
    package func disagreements(_ received: [Snapshot], against snapshots: [Snapshot]) -> [String] {
        // The JSON the app reads from `json` as `type`, as the comparison sees it.
        func read<T: Codable>(_ type: T.Type, _ json: Data, schema: JSONSchema?, assets: Set<String>) throws -> JSONRepresentation {
            let value: T = try JSONDecoder().decode(type, from: json, defaults: Self.defaults)
            let encoded: JSONRepresentation = try JSONRepresentation(value)
            let read: JSONRepresentation = schema?.sortingSets(in: encoded) ?? encoded
            guard !assets.isEmpty, case .object(let object) = read else { return read }
            return .object(object.map { pair in
                guard assets.contains(pair.key), case .string(let text) = pair.value, let url = URL(string: text),
                      let bytes = try? Data(contentsOf: url) else { return pair }
                return (key: pair.key, value: .string(bytes.assetName))
            })
        }

        var lines: [String] = []
        var back: [Snapshot.ID: Snapshot] = [:]
        for snapshot in received { back[snapshot.id] = snapshot }
        for snapshot in snapshots {
            let address: String = snapshot.id.text
            guard let type = types[snapshot.id.type], let json = snapshot.json else { continue }
            guard let other = back.removeValue(forKey: snapshot.id) else {
                lines.append("\(address) did not come back")
                continue
            }
            let schema: JSONSchema? = schemas[snapshot.id.type], assets: Set<String> = assetKeys[snapshot.id.type] ?? []
            guard let wrote = try? read(type, json, schema: schema, assets: assets) else { continue }
            guard let otherJSON = other.json else {
                lines.append("\(address) came back without JSON")
                continue
            }
            let came: JSONRepresentation
            do { came = try read(type, otherJSON, schema: schema, assets: assets) } catch {
                lines.append("\(address) came back unreadable as \(type): \(error)")
                continue
            }
            lines += wrote.changes(to: came).map { "\(address) \($0)" }
        }
        lines += back.keys.map(\.text).sorted().map { "\($0) came back, but was never sent" }
        return lines
    }

    /// The keys `fetch` fills when a value lacks them.
    static var defaults: JSONDefaults { [.booleans, .numbers, .strings, .collections] }
}

private extension JSONSchema {
    /// Sample `index` of a value this schema holds, with the values that most often change on a trip through a server,
    /// or plain ones when `plain` is true, as for an id. Each index takes the next of each kind's values, in turn.
    ///
    /// A recursive type's `reference` is `null`, so only a sample whose arrays are empty or whose optionals are `null`
    /// decodes, and the rest are left out. A `@Reference` or `@References` property is left out, since the holder's
    /// JSON never holds it.
    func sample(_ index: Int, plain: Bool = false) -> JSONRepresentation {
        switch self {
        case .annotated(let schema, _):
            return schema.sample(index, plain: plain)
        case .optional(let wrapped):
            return index % 4 == 3 && !plain ? .null : wrapped.sample(index, plain: plain)
        case .any:
            return .object([])
        case .null, .reference:
            return .null
        case .boolean:
            return .bool(index % 2 == 0)
        case let .integer(cases, minimum, maximum, _):
            if let cases, !cases.isEmpty {
                let sorted: [Int64] = cases.sorted()
                return .number(String(sorted[index % sorted.count]))
            }
            let range: ClosedRange<Int64> = (minimum ?? .min)...(maximum ?? .max)
            var values: [Int64] = plain ? [Int64(index) + 1] : [1, 0, -1, 2_147_483_648, .max, .min]
            values += [minimum, maximum].compactMap { $0 }
            values = values.filter(range.contains).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            return .number(String(values[index % values.count]))
        case .number(let format):
            let values: [String] = switch format {
            case .date: ["786543210.1234567", "0", "-978307200", "1000000000.5"]
            case .decimal: ["0.1", "12345678901234567890.123456789", "-0.001", "0"]
            case .float: ["0.1", "3.4028235e+38", "-1.5", "0"]
            default: ["0.5", "0", "0.1", "-273.15", "123456789.12345679", "1.7976931348623157e+308"]
            }
            return .number(values[index % values.count])
        case let .string(cases, format, _):
            if let cases, !cases.isEmpty {
                let sorted: [String] = cases.sorted()
                return .string(sorted[index % sorted.count])
            }
            let values: [String] = switch format {
            case .uuid: [String(format: "E621E1F8-C36C-495A-93FC-%012lX", index)]
            case .uriReference: plain ? ["https://example.com/\(index)"]
                : ["https://example.com/a%20b?q=1&r=%C3%A9#top", "relative/path", "file:///tmp/sample.txt"]
            case .base64: ["AAEC/w==", "", "SGVsbG8="]
            default: plain ? ["sample\(index)"]
                : ["Sample", "", "Zoe\u{0308}", "👩‍👩‍👧 \"quoted\" \\ / \n\t", String(repeating: "long ", count: 300), "_leading"]
            }
            return .string(values[index % values.count])
        case .array(let items):
            return .array(index % 3 == 1 ? [] : (0..<3).map { items.sample(index + $0, plain: plain) })
        case .set(let items):
            let elements: [JSONRepresentation] = index % 3 == 1 ? [] : (0..<3).map { items.sample(index + $0, plain: plain) }
            return .array(elements.reduce(into: []) { unique, element in
                if !unique.contains(where: { $0.text == element.text }) { unique.append(element) }
            })
        case let .dictionary(values, keys):
            guard index % 3 != 1 else { return .object([]) }
            // Each key is the text of a sample of the key schema, such as "1" for an `Int` key, kept once if both match.
            let names: [String] = [keys.sample(index, plain: true), keys.sample(index + 1, plain: plain)].map { key in
                if case .string(let text) = key { text } else { key.text }
            }
            return .object(names.enumerated().reduce(into: []) { pairs, name in
                if !pairs.contains(where: { $0.key == name.element }) {
                    pairs.append((key: name.element, value: values.sample(index + name.offset, plain: plain)))
                }
            })
        case .tuple(let items):
            return .array(items.enumerated().map { $1.sample(index + $0, plain: plain) })
        case .cases(let cases, _):
            // Each index takes the next case, in the order the enum lists them.
            guard !cases.isEmpty else { return .object([]) }
            let chosen = cases[index % cases.count]
            return .object([(key: chosen.key, value: chosen.value.sample(index, plain: plain))])
        case .object(let properties, _):
            return .object(properties.compactMap { property -> (key: String, value: JSONRepresentation)? in
                let isReference: Bool = property.value.annotations.contains { if case .keyword("reference", _) = $0 { true } else { false } }
                return isReference ? nil : (key: property.key, value: property.value.sample(index, plain: plain || property.key == "id"))
            })
        }
    }

    /// `value` with the elements of each set this schema holds in the order of their JSON text, so two sets with the
    /// same elements compare equal however each was encoded.
    func sortingSets(in value: JSONRepresentation) -> JSONRepresentation {
        switch (self, value) {
        case (.annotated(let schema, _), _), (.optional(let schema), _):
            schema.sortingSets(in: value)
        case (.set(let items), .array(let elements)):
            .array(elements.map { items.sortingSets(in: $0) }.sorted { $0.text < $1.text })
        case (.array(let items), .array(let elements)):
            .array(elements.map { items.sortingSets(in: $0) })
        case (.tuple(let items), .array(let elements)):
            .array(elements.enumerated().map { $0 < items.count ? items[$0].sortingSets(in: $1) : $1 })
        case (.dictionary(let values, _), .object(let object)):
            .object(object.map { (key: $0.key, value: values.sortingSets(in: $0.value)) })
        case (.object(let properties, _), .object(let object)), (.cases(let properties, _), .object(let object)):
            .object(object.map { pair in
                (key: pair.key, value: properties.first { $0.key == pair.key }?.value.sortingSets(in: pair.value) ?? pair.value)
            })
        default:
            value
        }
    }
}

private extension JSONRepresentation {
    /// Each change from this value to `other`, one line each, written as `JSONDifference` writes them:
    /// `~ $.created: 786543210.1234567 → 786543210.123` for a changed value, `- $.note: "a"` for one that did not come
    /// back, and `+ $.extra: 1` for one that was never sent.
    ///
    /// Text is compared by its UTF-8 bytes rather than as Swift compares strings, so a string or key in another Unicode
    /// normalization counts, as it does to a server.
    func changes(to other: JSONRepresentation, at path: Path = []) -> [String] {
        guard !text.utf8.elementsEqual(other.text.utf8) else { return [] }
        var lines: [String] = []
        switch (self, other) {
        case (.object(let object), .object(let otherObject)):
            // A `null` field is the same as a missing one. A key only one side has is a removal or an insertion.
            let pairs = object.filter { $0.value != .null }, otherPairs = otherObject.filter { $0.value != .null }
            for (key, value) in pairs {
                if let otherValue = otherPairs.first(where: { $0.key.utf8.elementsEqual(key.utf8) })?.value {
                    lines += value.changes(to: otherValue, at: path + [.key(key)])
                } else {
                    lines.append("- \(path + [.key(key)]): \(value.text)")
                }
            }
            for (key, value) in otherPairs where !pairs.contains(where: { $0.key.utf8.elementsEqual(key.utf8) }) {
                lines.append("+ \(path + [.key(key)]): \(value.text)")
            }
        case (.array(let array), .array(let otherArray)) where array.count == otherArray.count:
            for (index, pair) in zip(array, otherArray).enumerated() {
                lines += pair.0.changes(to: pair.1, at: path + [.index(index)])
            }
        default:
            break
        }
        // A change no part shows, such as a different shape or count, is the whole value's.
        return lines.isEmpty ? ["~ \(path): \(text) → \(other.text)"] : lines
    }
}
