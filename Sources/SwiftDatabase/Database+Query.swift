import CSQLite
import Foundation
import Versioning

extension Database {
    /// The stored rows of `type` in `zone` that `filter` accepts, in identifier order, leaving out removals.
    ///
    /// The filter runs in SQLite, reading each value as `fetch` decodes it: a non-optional `Bool`, number or `String`
    /// missing from an older version's JSON reads as `false`, `0` or `""`, and text compares as Swift's `String` does.
    ///
    /// - Throws: `DatabaseError` with `SQLITE_MISUSE` when part of `filter` has no SQL form, such as a key holding `"`.
    func rows(of type: String, where filter: JSONFilter, in zone: Server.Zone) throws(Error) -> [Row] {
        var arguments: [(any Sendable)?] = []
        // Qualified, since inside `json_each` a bare `value` names the element's own column.
        guard let condition: String = filter.sql(on: #""values".value"#, schema: schemas[type], arguments: &arguments) else {
            throw Error(code: SQLITE_MISUSE, message: "\(filter) has no SQL form.")
        }
        let (zoneCondition, zoneArguments) = Self.condition(for: zone)
        // The type is written out, not bound, so a partial index on one type, such as the links' own, applies.
        return try rows(where: "id ->> '$.type' = \(type.sqlLiteral) AND \(zoneCondition) AND value IS NOT NULL AND (\(condition))",
                        zoneArguments + arguments)
    }

    /// What decoding the value `id` needs in `userInfo` to fill its `@Reference` and `@References` properties: every
    /// saved link touching it, and its id. Empty for a type without any.
    func linkInfo(for id: Row.ID) throws(Error) -> [CodingUserInfoKey: any Sendable] {
        guard let schema = schemas[id.type], case .object(let properties, _) = schema else { return [:] }
        // Each property's name, such as `tags` for the macro's `_tags`.
        let names: [String] = properties.compactMap { property in
            property.value.annotations.contains { if case .keyword("reference", _) = $0 { true } else { false } } ? String(property.key.dropFirst()) : nil
        }
        guard !names.isEmpty else { return [:] }
        var links: [Relationship.Reference] = []
        for name in names {
            let holder = JSONRepresentation(identifier: Relationship.Reference.Path(type: id.type, path: name, id: id.id))
            let filter: JSONFilter = .or(.comparison(["source"], .equal, holder), .comparison(["target"], .equal, holder))
            for row in try rows(of: "Reference", where: filter, in: id.zone) {
                guard let json = row.json, let link = try? JSONDecoder().decode(Relationship.Reference.self, from: json) else {
                    log("unreadable link, left out", for: row.id)
                    continue
                }
                links.append(link)
            }
        }
        return [.links: links, .holder: id.id]
    }
}

extension JSONFilter {
    /// This filter as an SQLite condition on the JSON that `document` holds, such as the `value` column, binding its
    /// constants in order onto `arguments`, or `nil` when part of it has no SQL form.
    ///
    /// The condition is never `NULL`, so `NOT` is always its opposite: `nil` compares with `IS` and `IS NOT`, as in
    /// Swift, and an ordering of a missing value is false. A missing key that `fetch` fills, a non-optional `Bool`,
    /// number or `String` in `schema`, reads as `false`, `0` or `""`. Text compares with the `SWIFT` collation, so
    /// canonically equivalent strings are equal, as `String`'s `==` says.
    ///
    /// `contains` reads each element through `json_each`, as `e0`, then `e1` inside it, named by `depth`.
    func sql(on document: String, schema: JSONSchema?, depth: Int = 0, arguments: inout [(any Sendable)?]) -> String? {
        switch self {
        case let .comparison(path, op, constant):
            guard let location: String = path.sqlLiteral else { return nil }
            // The SQL value at the path: an element of `json_each` is already one, other JSON is read with `->>`.
            var value: String = path.isEmpty ? document : "\(document) ->> \(location)"
            let comparison: String = switch op {
            case .equal: "IS"
            case .notEqual: "IS NOT"
            case .less: "<"
            case .lessOrEqual: "<="
            case .greater: ">"
            case .greaterOrEqual: ">="
            }
            let isOrdering: Bool = op != .equal && op != .notEqual
            var collation: String = ""
            switch constant {
            case .null:
                return isOrdering ? "0" : "\(value) \(comparison) NULL"
            case .bool(let condition):
                arguments.append(Int64(condition ? 1 : 0))
            case .number(let text):
                // An integer binds exactly, since a `Double` rounds past 2^53.
                if let integer = Int64(text) { arguments.append(integer) } else if let number = Double(text) { arguments.append(number) } else { return nil }
            case .string(let text):
                arguments.append(text)
                collation = " COLLATE SWIFT"
            case .array, .object:
                // A whole list or object, compared as canonical JSON text, which only equality can do.
                guard !isOrdering, let text: String = constant.storedText else { return nil }
                arguments.append(text)
                return "\(path.isEmpty ? "json(\(document))" : "\(document) -> \(location)") \(comparison) json(?)"
            }
            if let missing: String = schema?.missingValue(at: path) {
                value = "COALESCE(\(value), \(missing))"
            }
            return isOrdering ? "COALESCE(\(value) \(comparison) ?\(collation), 0)" : "\(value) \(comparison) ?\(collation)"
        case let .contains(path, filter):
            guard let location: String = path.sqlLiteral else { return nil }
            let element: String = "e\(depth)"
            let elementSchema: JSONSchema? = switch schema?.schema(at: path)?.unwrapped {
            case .array(let items)?, .set(let items)?: items
            default: nil
            }
            guard let condition: String = filter.sql(on: "\(element).value", schema: elementSchema, depth: depth + 1, arguments: &arguments) else { return nil }
            return "EXISTS (SELECT 1 FROM json_each(\(document), \(location)) AS \(element) WHERE \(condition))"
        case let .and(lhs, rhs):
            guard let lhs: String = lhs.sql(on: document, schema: schema, depth: depth, arguments: &arguments),
                  let rhs: String = rhs.sql(on: document, schema: schema, depth: depth, arguments: &arguments) else { return nil }
            return "(\(lhs) AND \(rhs))"
        case let .or(lhs, rhs):
            guard let lhs: String = lhs.sql(on: document, schema: schema, depth: depth, arguments: &arguments),
                  let rhs: String = rhs.sql(on: document, schema: schema, depth: depth, arguments: &arguments) else { return nil }
            return "(\(lhs) OR \(rhs))"
        case let .not(filter):
            return filter.sql(on: document, schema: schema, depth: depth, arguments: &arguments).map { "NOT (\($0))" }
        case let .constant(result):
            return result ? "1" : "0"
        }
    }
}

private extension JSONSchema {
    /// The schema without annotations or optionality around it.
    var unwrapped: JSONSchema {
        switch self {
        case .annotated(let schema, _), .optional(let schema): schema.unwrapped
        default: self
        }
    }

    /// The schema of the value at `path`, or `nil` when the schema does not reach it.
    func schema(at path: JSONRepresentation.Path) -> JSONSchema? {
        var schema: JSONSchema = self
        for segment in path {
            switch (schema.unwrapped, segment) {
            case (.object(let properties, _), .key(let key)):
                guard let property: JSONSchema = properties.first(where: { $0.key == key })?.value else { return nil }
                schema = property
            case (.dictionary(let values), .key):
                schema = values
            case (.array(let items), .index), (.set(let items), .index):
                schema = items
            default:
                return nil
            }
        }
        return schema
    }

    /// The SQL literal `fetch` decodes the value at `path` as when its key is missing: `0` for a `Bool` or a number and
    /// `''` for a `String`. `nil` for anything else, such as an enum's cases, a `Date` or a `UUID`, which `fetch` does
    /// not fill this way, and for a value that is optional or inside an optional, which reads as `nil`.
    func missingValue(at path: JSONRepresentation.Path) -> String? {
        var schema: JSONSchema = self
        for segment in path {
            guard !schema.isOptional, let next: JSONSchema = schema.schema(at: [segment]) else { return nil }
            schema = next
        }
        guard !schema.isOptional else { return nil }
        return switch schema.unwrapped {
        case .boolean: "0"
        case .integer(let cases, _, _, _) where cases == nil: "0"
        case .number(let format) where format == nil || format == .decimal || format == .float: "0"
        case .string(let cases, let format, _) where cases == nil && format == nil: "''"
        default: nil
        }
    }

    /// Whether the schema, inside any annotations, is optional.
    var isOptional: Bool {
        switch self {
        case .annotated(let schema, _): schema.isOptional
        case .optional: true
        default: false
        }
    }
}

private extension JSONRepresentation.Path {
    /// The path as a quoted SQLite JSON path, such as `'$.rooms[0].name'`, or `nil` when a key holds `"`, which SQLite's
    /// paths cannot quote. A key of letters, digits and underscores is written bare, as an index's expression is.
    var sqlLiteral: String? {
        var text: String = "$"
        for segment in self {
            switch segment {
            case .index(let index):
                text += "[\(index)]"
            case .key(let key) where !key.isEmpty && key.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) && !key.first!.isNumber:
                text += "." + key
            case .key(let key):
                guard !key.contains("\"") else { return nil }
                text += ".\"\(key)\""
            }
        }
        return text.sqlLiteral
    }
}

extension String {
    /// This text as a quoted SQL string literal, such as `'it''s'`.
    var sqlLiteral: String {
        "'" + replacingOccurrences(of: "'", with: "''") + "'"
    }
}
