import Foundation
import Versioning

/// A three-way JSON merge guided by a schema that never throws.
///
/// It merges as `JSONRepresentation.merging(_:base:under:)` does: a value only one side changed keeps
/// that side, objects merge property by property, dictionaries by key, sets by membership and arrays
/// element by element. Two additions make it total and a little smarter:
/// - An array whose elements are objects with an `"id"` property, and that cannot merge element by
///   element, merges by `"id"` instead, so each side's additions, edits and removals survive.
/// - Every remaining conflict takes the `favoring` side, so a merge always produces a value.
/// - Given the registered type's own merge, `typed`, it lets that type and its `Mergeable` subtypes
///   settle what they can whenever every version decodes.
///
/// It never decodes, so it merges values the current Swift type cannot read. Without a schema, it
/// infers one from the three versions, which finds objects and arrays of identified objects but cannot
/// tell a set from an array or an optional property from a removed one.
///
/// ```swift
/// let merge = JSONMerge(favoring: .ours, using: try JSONSchema(for: Note.self))
/// let (merged, conflicts) = merge.merged(ours, theirs, base: base)
/// ```
struct JSONMerge: Sendable {
    /// The side kept wherever both sides changed a value differently.
    var favoring: KeepMerge<JSONRepresentation>
    /// The shape of the values merged, or `nil` to infer it from them.
    var schema: JSONSchema?
    /// The registered type's own merge, which honors `Mergeable`, or `nil` to merge by JSON alone.
    var typed: TypedMerge?

    init(favoring: KeepMerge<JSONRepresentation> = .ours, using schema: JSONSchema? = nil, typed: TypedMerge? = nil) {
        self.favoring = favoring
        self.schema = schema
        self.typed = typed
    }
}

extension JSONMerge {
    /// A type's own merge of `ours` and `theirs` into the JSON `merged` already found, or `nil` when a version
    /// does not decode as that type.
    typealias TypedMerge = @Sendable (
        _ merged: JSONRepresentation,
        _ ours: JSONRepresentation,
        _ theirs: JSONRepresentation,
        _ base: JSONRepresentation?,
        _ favoring: KeepMerge<JSONRepresentation>
    ) -> JSONRepresentation?

    /// `type`'s own merge, as `DefaultMergeStrategy` runs it, so `type` and each `Mergeable` property at any
    /// depth merge by their own rules. Keys `type` does not know keep their JSON merge.
    static func typed<T: Codable & Sendable>(_ type: T.Type) -> TypedMerge {
        { merged, ours, theirs, base, favoring in
            guard let mine = try? ours.decode(T.self), let yours = try? theirs.decode(T.self) else { return nil }
            let strategy = DefaultMergeStrategy<T>(favoring: favoring.retyped())
            let result: T?
            if let base {
                guard let original = try? base.decode(T.self) else { return nil }
                result = try? strategy.merge(base: original, ours: mine, theirs: yours)
            } else {
                result = try? strategy.merge(ours: mine, theirs: yours)
            }
            guard let result, let typedJSON = try? JSONRepresentation(result) else { return nil }
            // What the type's rules changed, laid over the JSON merge, so unknown keys survive.
            guard let plain = try? JSONRepresentation(merged.decode(T.self)) else { return typedJSON }
            return merged.applying(typedJSON.difference(from: plain)) ?? typedJSON
        }
    }
}

extension JSONMerge {
    /// `ours` merged with `theirs`, along with the path of every conflict, each already settled by `favoring`.
    func merged(
        _ ours: JSONRepresentation,
        _ theirs: JSONRepresentation,
        base: JSONRepresentation?
    ) -> (merged: JSONRepresentation, conflicts: [JSONRepresentation.Path]) {
        let schema = schema ?? JSONSchema(inferredFrom: [ours, theirs] + (base.map { [$0] } ?? []))
        let result = ours.merging(theirs, base: base, under: schema)
        var merged = result.merged
        var conflicts: [JSONRepresentation.Path] = []
        for path in result.conflicts {
            if let element = schema.schema(at: path)?.identifiedElement,
               case .array(let mine)? = ours[path], case .array(let yours)? = theirs[path],
               let result = JSONMerge(favoring: favoring, using: element).mergedByID(mine, yours, base: base?[path]?.elements) {
                merged[path] = .array(result.merged)
                conflicts += result.conflicts.map { path + $0 }
            } else {
                if case .theirs = favoring { merged[path] = theirs[path] }
                conflicts.append(path)
            }
        }
        guard let typed, let settled = typed(merged, ours, theirs, base, favoring) else { return (merged, conflicts) }
        // A conflict the type's own rules changed is settled, not a conflict.
        return (settled, conflicts.filter { settled[$0] == merged[$0] })
    }

    /// The merged JSON text, or the favored side's text unchanged when either side is not valid JSON.
    func merge(base: String?, ours: String, theirs: String) -> String {
        guard let mine = JSONRepresentation(text: ours), let yours = JSONRepresentation(text: theirs) else {
            return if case .theirs = favoring { theirs } else { ours }
        }
        return merged(mine, yours, base: base.flatMap(JSONRepresentation.init(text:))).merged.description
    }

    /// Arrays of objects merged by their `"id"`, in ours's order with elements only theirs has at the end,
    /// or `nil` when any element has no `"id"`. Here `self` merges one element.
    private func mergedByID(
        _ ours: [JSONRepresentation],
        _ theirs: [JSONRepresentation],
        base: [JSONRepresentation]?
    ) -> (merged: [JSONRepresentation], conflicts: [JSONRepresentation.Path])? {
        guard let oursByID = ours.byID, let theirsByID = theirs.byID else { return nil }
        let baseByID = base?.byID ?? [:]
        var merged: [JSONRepresentation] = []
        var conflicts: [JSONRepresentation.Path] = []

        for mine in ours {
            let original = baseByID[mine["id"]!]
            if let yours = theirsByID[mine["id"]!] {
                let result = self.merged(mine, yours, base: original)
                conflicts += result.conflicts.map { [.index(merged.count)] + $0 }
                merged.append(result.merged)
            } else if let original, mine != original {
                // Theirs removed what ours changed.
                conflicts.append([.index(merged.count)])
                if case .ours = favoring { merged.append(mine) }
            } else if original == nil {
                merged.append(mine)  // Ours added it.
            }
        }
        for yours in theirs where oursByID[yours["id"]!] == nil {
            let original = baseByID[yours["id"]!]
            if let original, yours != original {
                // Ours removed what theirs changed.
                conflicts.append([.index(merged.count)])
                if case .theirs = favoring { merged.append(yours) }
            } else if original == nil {
                merged.append(yours)  // Theirs added it.
            }
        }
        return (merged, conflicts)
    }
}

extension JSONMerge: MergeStrategy {
    func merge(base: JSONRepresentation, ours: JSONRepresentation, theirs: JSONRepresentation) throws(MergeConflict) -> JSONRepresentation {
        merged(ours, theirs, base: base).merged
    }

    func merge(ours: JSONRepresentation, theirs: JSONRepresentation) throws(MergeConflict) -> JSONRepresentation {
        merged(ours, theirs, base: nil).merged
    }
}

extension JSONRepresentation {
    /// The JSON `text` parses to, or `nil` when it is not valid JSON.
    init?(text: String) {
        guard let value = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(text.utf8)) else { return nil }
        self = value
    }
}

private extension KeepMerge {
    /// The same side, for another type of value.
    func retyped<Other>() -> KeepMerge<Other> {
        switch self {
        case .ours: .ours
        case .theirs: .theirs
        }
    }
}

private extension JSONRepresentation.Path {
    static func + (lhs: Self, rhs: Self) -> Self {
        var path = lhs
        path.append(contentsOf: rhs)
        return path
    }
}

private extension JSONRepresentation {
    var elements: [JSONRepresentation]? {
        if case .array(let elements) = self { elements } else { nil }
    }
}

private extension [JSONRepresentation] {
    /// Each element keyed by its `"id"`, keeping the first of any repeated id, or `nil` when one has no `"id"`.
    var byID: [JSONRepresentation: JSONRepresentation]? {
        var result: [JSONRepresentation: JSONRepresentation] = [:]
        for element in self {
            guard let id = element["id"] else { return nil }
            if result[id] == nil { result[id] = element }
        }
        return result
    }
}

private extension JSONSchema {
    /// The schema of the value at `path`, or `nil` when the schema does not describe it.
    func schema(at path: JSONRepresentation.Path) -> JSONSchema? {
        var current: JSONSchema? = self
        for segment in path {
            current = switch (current?.unwrapped, segment) {
            case (.object(let properties)?, .key(let key)): properties.first { $0.key == key }?.value
            case (.dictionary(let value)?, .key): value
            case (.array(let element)?, .index), (.set(let element)?, .index): element
            default: nil
            }
        }
        return current
    }

    /// The element schema when this is an array of objects with an `"id"` property.
    var identifiedElement: JSONSchema? {
        guard case .array(let element) = unwrapped, case .object(let properties) = element.unwrapped,
              properties.contains(where: { $0.key == "id" }) else { return nil }
        return element
    }

    var unwrapped: JSONSchema {
        if case .optional(let wrapped) = self { wrapped.unwrapped } else { self }
    }
}

extension JSONSchema {
    /// A schema describing every one of `values`: a key or `null` that only some values have is optional,
    /// and an integer where another value has a decimal is a number.
    init(inferredFrom values: [JSONRepresentation]) {
        self = values.lazy.map(Self.inferred(from:)).reduce(nil) { (partial: JSONSchema?, next) in
            partial?.unified(with: next) ?? next
        } ?? .null
    }
}

private extension JSONSchema {
    static func inferred(from value: JSONRepresentation) -> JSONSchema {
        switch value {
        case .null: .null
        case .bool: .boolean
        case .number(let text): text.contains { ".eE".contains($0) } ? .number : .integer()
        case .string: .string()
        case .array(let elements): .array(JSONSchema(inferredFrom: elements))
        case .object(let pairs): .object(pairs.map { (key: $0.key, value: inferred(from: $0.value)) })
        }
    }

    /// A schema describing what either schema describes. Shapes that cannot combine keep this one.
    func unified(with other: JSONSchema) -> JSONSchema {
        switch (self, other) {
        case (.null, .null):
            .null
        case (.null, let schema), (let schema, .null):
            .optional(schema.unwrapped)
        case (.optional(let wrapped), _):
            .optional(wrapped.unified(with: other).unwrapped)
        case (_, .optional(let wrapped)):
            .optional(unified(with: wrapped).unwrapped)
        case (.integer, .integer), (.boolean, .boolean):
            self
        case (.integer, .number), (.number, .integer), (.number, .number):
            .number
        case (.string, .string):
            .string()
        // An empty array infers `.null` elements, so it takes the other array's.
        case (.array(.null), .array(let element)), (.array(let element), .array(.null)):
            .array(element)
        case (.array(let mine), .array(let yours)):
            .array(mine.unified(with: yours))
        case (.object(let mine), .object(let yours)):
            .object(Self.unified(mine, yours))
        default:
            self
        }
    }

    /// Keys in both are unified, and keys in only one are optional, in `mine`'s order with new keys at the end.
    static func unified(_ mine: Properties, _ yours: Properties) -> Properties {
        var result: Properties = mine.map { property in
            let match = yours.first { $0.key == property.key }
            return (key: property.key, value: match.map { property.value.unified(with: $0.value) } ?? .optional(property.value.unwrapped))
        }
        for property in yours where !mine.contains(where: { $0.key == property.key }) {
            result.append((key: property.key, value: .optional(property.value.unwrapped)))
        }
        return result
    }
}
