import CSQLite
public import Foundation
import Synchronization
import Versioning

extension Database {
    /// The stored rows of `type` in `zone` that `filter` accepts, in identifier order, leaving out removals.
    ///
    /// The filter runs in SQLite, reading each value as `fetch` decodes it: a non-optional `Bool`, number or `String`
    /// missing from an older version's JSON reads as `false`, `0` or `""`, and text compares as Swift's `String` does.
    ///
    /// - Throws: `DatabaseError.table` with `SQLITE_MISUSE` when part of `filter` has no SQL form, such as a key
    ///   holding `"`.
    func rows(of type: String, where filter: JSONFilter, in zone: Zone) throws(Error) -> [Snapshot] {
        var arguments: [(any Sendable)?] = []
        // Qualified, since inside `json_each` a bare `value` names the element's own column.
        guard let condition: String = filter.sql(on: #""values".value"#, schema: schemas[type], arguments: &arguments) else {
            throw .table(code: SQLITE_MISUSE, message: "\(filter) has no SQL form.")
        }
        let (zoneCondition, zoneArguments) = Self.condition(for: zone)
        // The type is written out, not bound, so a partial index on one type, such as the references' own, applies.
        return try rows(where: "id ->> '$.type' = \(type.sqlLiteral) AND \(zoneCondition) AND value IS NOT NULL AND (\(condition))",
                        zoneArguments + arguments)
    }

    /// The values of `type` in `zone` that `predicate` accepts, sorted by `sortBy`, past the first `offset`, and at
    /// most `limit` of them, as `ModelContext.fetch(_:)`.
    ///
    /// The answer is exactly what Swift gives by decoding every value of `type`, as `fetch(_:id:in:)` does with its
    /// relationships filled, then `filter`, `sorted(using:)`, `dropFirst(offset)` and `prefix(limit)`. SQLite is only a
    /// faster way to it: the predicate always runs there, and a sort it cannot express, such as one by a computed
    /// property, runs in Swift on the values the predicate accepts. Values that sort the same keep the order of their ids.
    ///
    /// - Throws: `DatabaseError.unsupportedPredicate` when SQLite cannot run part of `predicate`, such as a computed
    ///   property, rather than decode every value of `type` to run it in Swift.
    ///
    /// ```swift
    /// let recent: [Note] = try database.fetch(Note.self, where: #Predicate { $0.isPinned }, sortBy: [SortDescriptor(\.title)], limit: 20)
    /// ```
    public func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = [], offset: Int = 0, limit: Int? = nil, in zone: Zone = .default
    ) throws(Error) -> [T] where T.ID: Codable & Sendable {
        try fetch(type, where: predicate, sortBy: sortBy, offset: offset, limit: limit, excluding: [], in: zone)
    }

    /// The values the public `fetch` returns, leaving out each value whose id is in `excluded`, as a context's drafts.
    func fetch<T: Codable & Identifiable>(
        _ type: T.Type, where predicate: Predicate<T>?, sortBy: [SortDescriptor<T>], offset: Int, limit: Int?, excluding excluded: Set<Snapshot.ID>, in zone: Zone
    ) throws(Error) -> [T] where T.ID: Codable & Sendable {
        let name: String = String(describing: type)
        var arguments: [(any Sendable)?] = []
        let condition: String = try self.condition(of: name, where: predicate, excluding: excluded, in: zone, arguments: &arguments)
        // Every term must translate, or Swift sorts it all.
        let terms: [String?] = sortBy.map { $0.sql(on: #""values".value"#, schema: schemas[name]) }
        let isSorted: Bool = !terms.contains(nil)
        let order: String = (isSorted ? terms.compactMap(\.self) : []).map { $0 + ", " }.joined() + "id"
        if isSorted { arguments += [Int64(limit ?? -1), Int64(offset)] }
        var rows: [(id: Snapshot.ID, json: String)] = []
        for columns in try execute(#"SELECT id, value FROM "values" WHERE \#(condition) ORDER BY \#(order)\#(isSorted ? " LIMIT ? OFFSET ?" : "")"#, arguments) {
            guard let text = columns[0] as? String, let id = Snapshot.ID(text: text), let json = columns[1] as? String else { continue }
            rows.append((id, json))
        }
        // Every value's references in one statement, sorted out by value, rather than a statement for each.
        let hasReferences: Bool = schemas[name]?.referenceNames.isEmpty == false
        let references: [[String]: [Relationship.Reference]] = hasReferences ? .init(byEnd: try self.references(of: rows.map(\.id))) : [:]
        var values: [T] = []
        for (id, json) in rows {
            let userInfo: [CodingUserInfoKey: any Sendable] = hasReferences
                ? [.references: references[[id.type, id.id.text], default: []], .holder: id.id, .holderType: id.type, .zone: JSONRepresentation(identifier: id.zone)]
                : [:]
            if let value: T = decode(type, from: resolvingAssets(in: Data(json.utf8), type: name), id: id, userInfo: userInfo) { values.append(value) }
        }
        guard !isSorted else { return values }
        return Array(values.sorted(using: sortBy).dropFirst(offset).prefix(limit ?? .max))
    }

    /// How many values of `type` in `zone` `predicate` accepts, as `ModelContext.fetchCount(_:)`, counted by SQLite
    /// without decoding any.
    ///
    /// - Throws: `DatabaseError.unsupportedPredicate` when SQLite cannot run part of `predicate`.
    public func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>? = nil, in zone: Zone = .default) throws(Error) -> Int where T.ID: Codable & Sendable {
        try count(type, where: predicate, excluding: [], in: zone)
    }

    /// The count the public `count` returns, leaving out each value whose id is in `excluded`, as a context's drafts.
    func count<T: Codable & Identifiable>(_ type: T.Type, where predicate: Predicate<T>?, excluding excluded: Set<Snapshot.ID>, in zone: Zone) throws(Error) -> Int where T.ID: Codable & Sendable {
        var arguments: [(any Sendable)?] = []
        let condition: String = try self.condition(of: String(describing: type), where: predicate, excluding: excluded, in: zone, arguments: &arguments)
        return try execute(#"SELECT count(*) FROM "values" WHERE \#(condition)"#, arguments).first?.first.flatMap { ($0 as? String).flatMap(Int.init) } ?? 0
    }

    /// The SQL condition selecting the stored values of type `name` in `zone`, but not `excluded`, that `predicate`
    /// accepts, binding its constants onto `arguments`.
    ///
    /// - Throws: `.unsupportedPredicate` when SQLite cannot run part of `predicate`.
    func condition<T: Decodable>(
        of name: String, where predicate: Predicate<T>?, excluding excluded: Set<Snapshot.ID>, in zone: Zone, arguments: inout [(any Sendable)?]
    ) throws(Error) -> String {
        let (zoneCondition, zoneArguments) = Self.condition(for: zone)
        arguments += zoneArguments
        // The type is written out, not bound, so a partial index on one type, such as the references' own, applies.
        var condition: String = "id ->> '$.type' = \(name.sqlLiteral) AND \(zoneCondition) AND value IS NOT NULL"
        if !excluded.isEmpty {
            condition += " AND id NOT IN (SELECT value FROM json_each(?))"
            arguments.append(JSONRepresentation.array(excluded.map { .string($0.text) }).storedText)
        }
        guard let predicate else { return condition }
        let filter = try PredicateSQL(predicate, on: #""values".value"#, schema: schemas[name], relationships: relationships, zone: (zoneCondition, zoneArguments))
        arguments += filter.arguments
        return condition + " AND (\(filter.condition))"
    }

    /// What decoding the value `id` needs in `userInfo` to fill its `@Reference` and `@References` properties: every
    /// saved reference touching it, and its id. Empty for a type without any.
    func referenceInfo(for id: Snapshot.ID) throws(Error) -> [CodingUserInfoKey: any Sendable] {
        guard schemas[id.type]?.referenceNames.isEmpty == false else { return [:] }
        return try connection.withLock { (connection) throws(Error) in try referenceInfo(for: id, in: connection) }
    }

    /// What decoding the value `id` needs in `userInfo`, as `referenceInfo(for:)` describes, through `connection`, such
    /// as inside a write.
    func referenceInfo(for id: Snapshot.ID, in connection: borrowing Connection) throws(Error) -> [CodingUserInfoKey: any Sendable] {
        guard schemas[id.type]?.referenceNames.isEmpty == false else { return [:] }
        return [.references: try references(of: id, in: connection), .holder: id.id, .holderType: id.type, .zone: JSONRepresentation(identifier: id.zone)]
    }

    /// Every saved reference touching the value `id`, through any of its `@Reference` and `@References` properties or
    /// as the target of a one-sided reference.
    func references(of id: Snapshot.ID) throws(Error) -> [Relationship.Reference] {
        try references(of: [id])
    }

    /// Every saved reference touching any of `ids`, as `references(of:)` reads one value's.
    func references(of ids: [Snapshot.ID]) throws(Error) -> [Relationship.Reference] {
        try connection.withLock { (connection) throws(Error) in try references(of: ids, in: connection) }
    }

    /// Every saved reference touching the value `id`, as `references(of:)` reads them, through `connection`, such as
    /// inside a write.
    func references(of id: Snapshot.ID, in connection: borrowing Connection) throws(Error) -> [Relationship.Reference] {
        try references(of: [id], in: connection)
    }

    /// Every saved reference touching any of `ids`, as `references(of:)` reads them, through `connection`: one
    /// statement for each zone, however many values there are.
    ///
    /// Each end that can hold a value is matched: one for each of its properties, such as
    /// `{"id":"\"n1\"","path":"tags","type":"Note"}`, and one without a property for the target of a one-sided
    /// reference.
    func references(of ids: [Snapshot.ID], in connection: borrowing Connection) throws(Error) -> [Relationship.Reference] {
        var references: [Relationship.Reference] = []
        for (zone, ids) in Dictionary(grouping: ids, by: \.zone) {
            var ends: [Relationship.Reference.Path] = []
            for id in ids {
                ends.append(Relationship.Reference.Path(type: id.type, path: nil, id: id.id))
                for name in schemas[id.type]?.referenceNames ?? [] {
                    ends.append(Relationship.Reference.Path(type: id.type, path: name, id: id.id))
                }
            }
            references += try self.references(at: ends, in: zone, in: connection)
        }
        return references
    }

    /// Every saved reference in `zone` holding any of `ends`, through `connection`, in one statement.
    ///
    /// Each end is matched exactly, which the `Reference.source` and `Reference.target` indexes serve. The ends go in
    /// as one JSON list, which each index is searched for once.
    func references(at ends: [Relationship.Reference.Path], in zone: Zone, in connection: borrowing Connection) throws(Error) -> [Relationship.Reference] {
        // As canonical JSON, the text the stored ends are compared as, which `Path` encodes as: keys sorted, and no
        // `path` without a property. Built directly, since encoding thousands of paths is slow.
        let list: String = JSONRepresentation.array(ends.map { end in
            .object([("id", .string(end.id))] + (end.path.map { [("path", .string($0))] } ?? []) + [("type", .string(end.type))])
        }).text
        let (zoneCondition, zoneArguments) = Self.condition(for: zone)
        // The type is written out, not bound, so the partial indexes on the references apply. Each side of the union
        // searches one of them, and the union drops a reference holding two of the ends.
        let select: String = #"SELECT id, value FROM "values" WHERE id ->> '$.type' = 'Reference' AND \#(zoneCondition) AND value IS NOT NULL"#
        let sql: String = "\(select) AND value ->> '$.source' IN (SELECT value FROM json_each(?)) UNION \(select) AND value ->> '$.target' IN (SELECT value FROM json_each(?))"
        let arguments: [(any Sendable)?] = zoneArguments + [list] + zoneArguments + [list]
        // As one JSON list, decoded at once, which is far quicker than decoding each reference on its own.
        let decoder = JSONDecoder()
        if let text = try connection.execute("SELECT json_group_array(json(value)) FROM (\(sql))", arguments).first?.first as? String,
           let references = try? decoder.decode([Relationship.Reference].self, from: Data(text.utf8)) {
            return references
        }
        // One of them is unreadable, so each is read on its own to leave out only those.
        var references: [Relationship.Reference] = []
        for columns in try connection.execute(sql, arguments) {
            guard let text = columns[1] as? String, let reference = try? decoder.decode(Relationship.Reference.self, from: Data(text.utf8)) else {
                log("\(columns[0] as? String ?? "?") unreadable reference, left out")
                continue
            }
            references.append(reference)
        }
        return references
    }
}

extension JSONSchema {
    /// The name of each top-level `@Reference` and `@References` property, such as `tags` for the macro's `_tags`.
    var referenceNames: [String] {
        guard case .object(let properties, _) = self else { return [] }
        return properties.compactMap { property in
            property.value.annotations.contains { if case .keyword("reference", _) = $0 { true } else { false } } ? String(property.key.dropFirst()) : nil
        }
    }
}

extension JSONFilter {
    /// This filter as an SQLite condition on the JSON that `document` holds, such as the `value` column, binding its
    /// constants in order onto `arguments`, or `nil` when part of it has no SQL form.
    ///
    /// The condition is never `NULL`, so `NOT` is always its opposite: `nil` compares with `IS` and `IS NOT`, as in
    /// Swift, and an ordering of a missing value is false. A missing key that `fetch` fills, a non-optional `Bool`,
    /// number or `String` in `schema`, reads as `false`, `0` or `""`. Text compares with the `SWIFT` collation, so
    /// canonically equivalent strings are equal, as `String`'s `==` says, and a `String` method runs as the SQL
    /// function `Connection.configure()` names after it, which calls the method itself.
    ///
    /// `contains` reads each element through `json_each`, as `e0`, then `e1` inside it, named by `depth`.
    func sql(on document: String, schema: JSONSchema?, depth: Int = 0, arguments: inout [(any Sendable)?]) -> String? {
        switch self {
        case let .comparison(path, op, constant):
            // A to-one relationship, read as its target's id, such as `note.folder.id == id`, or as `nil` or not.
            if depth == 0, let first = path.first, let reference = schema?.reference(at: [first]) {
                guard path.count == 1 else { return nil }
                let filter: JSONFilter = constant == .null ? .constant(true) : .comparison([], .equal, constant)
                guard op == .equal || op == .notEqual,
                      let rows = Relationship.references(through: reference, where: { filter.sql(on: $0, schema: reference.element, depth: 1, arguments: &arguments) })
                else { return nil }
                // `== nil` holds no reference, and `!= id` holds none to `id`.
                return (op == .equal) == (constant == .null) ? "(NOT \(rows.exists))" : rows.exists
            }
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
            // A to-many relationship, such as `note.tags.contains { $0 == id }`.
            if depth == 0, let first = path.first, let reference = schema?.reference(at: [first]) {
                guard path.count == 1 else { return nil }
                return Relationship.references(through: reference, where: { filter.sql(on: $0, schema: reference.element, depth: 1, arguments: &arguments) })?.exists
            }
            guard let location: String = path.sqlLiteral else { return nil }
            let element: String = "e\(depth)"
            let elementSchema: JSONSchema? = switch schema?.schema(at: path)?.unwrapped {
            case .array(let items)?, .set(let items)?: items
            default: nil
            }
            guard let condition: String = filter.sql(on: "\(element).value", schema: elementSchema, depth: depth + 1, arguments: &arguments) else { return nil }
            return "EXISTS (SELECT 1 FROM json_each(\(document), \(location)) AS \(element) WHERE \(condition))"
        case let .string(path, method, text):
            guard let location: String = path.sqlLiteral else { return nil }
            var value: String = path.isEmpty ? document : "\(document) ->> \(location)"
            if let missing: String = schema?.missingValue(at: path) {
                value = "COALESCE(\(value), \(missing))"
            }
            arguments.append(text)
            return "\(method.rawValue)(\(value), ?)"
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

extension Database {
    /// Makes the index of each `@Indexed` property that has none, and drops each index no property asks for any longer,
    /// such as one an earlier version made, or one ordered by a locale or a system the device has left.
    ///
    /// The reference rows are indexed the same way, at both ends, whenever a type has a reference. The database owns
    /// every index on its values: any but its fixed ones on the identifier is one of these.
    func updateIndexes() throws(Error) {
        var indexed: [String: JSONSchema] = schemas
        if !relationships.isEmpty {
            do { indexed[String(describing: Relationship.Reference.self)] = try JSONSchema(for: Relationship.Reference.self) } catch {
                throw .schema("Cannot describe \(Relationship.Reference.self): \(error)")
            }
        }
        let wanted: [String: String] = try indexed.indexes()
        var made: [String: String] = [:]
        for columns in try execute(#"SELECT name, sql FROM sqlite_schema WHERE type = 'index' AND tbl_name = 'values' AND sql IS NOT NULL AND name NOT IN ('values_type', 'values_zone_type', 'values_pending')"#) {
            if let name = columns[0] as? String, let sql = columns[1] as? String { made[name] = sql }
        }
        for (name, sql) in made where wanted[name] != sql {
            try execute("DROP INDEX \(name.sqlIdentifier)")
        }
        for (name, sql) in wanted where made[name] != sql {
            try execute(sql)
        }
    }
}

extension Dictionary<String, JSONSchema> {
    /// The statement making the index of each `@Indexed` property of each registered type, by the index's name, such as
    /// `Note.title`: ordered by zone, then by the property, read as every predicate and sort reads it, and holding only
    /// that type's values, as each query of it asks.
    ///
    /// Text is compared in `String`'s own order, and sorted by the comparator a `SortDescriptor` names, `.localizedStandard`
    /// unless told otherwise, so on Apple platforms it has a second index in that order. That order belongs to the
    /// device's locale and system, so its name, such as `Note.title localizedStandard en_US 26.1.0`, holds both, and a
    /// device that changes either makes it again as the database opens.
    ///
    /// A struct is indexed as its whole JSON, which serves `==` on the whole struct, as the ends of each reference are.
    ///
    /// - Throws: `.schema` for an index on a list or a dictionary, which no index can serve, or inside a list or a
    ///   dictionary, which no index can reach.
    func indexes() throws(DatabaseError) -> [String: String] {
        var statements: [String: String] = [:]
        for (type, schema) in self where !type.isStorageName {
            var found: Int = 0
            /// Adds the index of each indexed property of the struct `object`, at `path` in the type's JSON, and of each
            /// struct it holds.
            func visit(_ object: JSONSchema.Properties, at path: JSONRepresentation.Path) throws(DatabaseError) {
                for (key, property) in object {
                    let path: JSONRepresentation.Path = path + [.key(key)]
                    let name: String = ([type] + path.compactMap { if case .key(let key) = $0 { key } else { nil } }).joined(separator: ".")
                    if property.annotations.contains(.keyword("index")) {
                        found += 1
                        guard let value: String = path.sql(on: "value", schema: schema) else {
                            throw .schema("@Indexed \(name) has a key holding \", which SQLite cannot read.")
                        }
                        var collations: [String: String] = [name: ""]
                        switch property.unwrapped {
                        case .string(let cases, let format, _) where cases == nil && format == nil:
                            collations[name] = " COLLATE SWIFT"
                            #if canImport(Darwin)
                            let system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
                            let order: String = "localizedStandard \(Locale.current.identifier) \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
                            collations["\(name) \(order)"] = " COLLATE LOCALIZED_STANDARD"
                            #endif
                        case .boolean, .integer, .number, .string, .object:
                            break
                        default:
                            throw .schema("@Indexed \(name) holds a list or a dictionary, which no index can serve. Index a String, a number, a Bool, a Date, a UUID, an enum or a struct.")
                        }
                        for (index, collation) in collations {
                            statements[index] = "CREATE INDEX \(index.sqlIdentifier) ON \"values\" (id -> '$.zone', \(value)\(collation)) "
                                + "WHERE id ->> '$.type' = \(type.sqlLiteral) AND value IS NOT NULL"
                        }
                    }
                    if case .object(let properties, _) = property.unwrapped { try visit(properties, at: path) }
                }
            }
            if case .object(let properties, _) = schema.unwrapped { try visit(properties, at: []) }
            guard schema.json.count(of: "x-index") == found else {
                throw .schema("\(type) has an @Indexed inside a list or a dictionary, which no index can reach.")
            }
        }
        return statements
    }
}

extension Relationship {
    /// Whether the stored value `"values".id` holds a reference through the relationship `reference` whose other end's
    /// id meets `condition`, as `exists`, and how many it holds, as `count`, or `nil` when `condition` has no SQL. Each
    /// reads the rows of the `references` view as `l`.
    ///
    /// Either end of a reference may be the holder, as on a property that is its own other side, so `condition` is
    /// asked once for each, given the SQL that reads the other end's id, and each end is read on its own: SQLite reads
    /// an `OR` of both ends by scanning every reference, for each value tested. Each reference stores the holder's end
    /// with its keys sorted and the value's id as canonical JSON text in a string, so that end is rebuilt from the
    /// row's id and matched exactly, which the `Reference.source` and `Reference.target` indexes serve. The other end's id
    /// reads as `json_each` reads an element: a number or text as itself, an object as JSON. Only references in the
    /// value's own zone count, since a value with the same id in another zone holds its own. A value never refers to
    /// itself through one property, so no reference is counted at both ends.
    static func references<E: Error>(
        through reference: (type: String, name: String, element: JSONSchema?), where condition: (_ otherID: String) throws(E) -> String?
    ) throws(E) -> (exists: String, count: String)? {
        // `|| ''` drops the JSON subtype `->` gives, so `json_quote` quotes the id's text rather than passing it on.
        let holder: String = #"json('{"id":' || json_quote(("values".id -> '$.id') || '') || "#
            + ",\"path\":\"\(reference.name)\",\"type\":\"\(reference.type)\"}".sqlLiteral + ")"
        var ends: [String] = []
        for (near, far) in [("source", "target"), ("target", "source")] {
            guard let condition: String = try condition("json_extract(l.\(far) ->> '$.id', '$')") else { return nil }
            ends.append("FROM \"references\" AS l WHERE l.\(near) = \(holder) AND l.id -> '$.zone' IS \"values\".id -> '$.zone' AND \(condition)")
        }
        return ("(" + ends.map { "EXISTS (SELECT 1 \($0))" }.joined(separator: " OR ") + ")",
                "(" + ends.map { "(SELECT count(*) \($0))" }.joined(separator: " + ") + ")")
    }
}

extension SortDescriptor where Compared: Decodable {
    /// This descriptor as an `ORDER BY` term on the JSON `document`, or `nil` when SQL cannot sort exactly as it does,
    /// such as by a computed property, or by a value whose Swift order is not its stored order, such as an enum, a
    /// `UUID` or a `Decimal`.
    ///
    /// Text sorts with the collation of the descriptor's comparator, so `SortDescriptor(\.title)` sorts as Finder
    /// does. Linux has no localized comparators, so there a sort by one runs in Swift. Numbers and dates sort by value.
    /// A missing key `fetch` fills reads as its default, and `nil` sorts first, as in Swift, and last in reverse.
    func sql(on document: String, schema: JSONSchema?) -> String? {
        guard let keyPath, let path = JSONRepresentation.Path(keyPath: keyPath), let value: String = path.sql(on: document, schema: schema),
              let stored: JSONSchema = schema?.schema(at: path) else { return nil }
        var collation: String = ""
        switch stored.unwrapped {
        case .string(let cases, let format, _) where cases == nil && format == nil:
            var comparator: String.StandardComparator? = stringComparator
            comparator?.order = .forward
            if comparator == nil {
                collation = " COLLATE SWIFT"
            } else if comparator == .lexical {
                collation = " COLLATE LEXICAL"
            } else {
                #if canImport(Darwin)
                if comparator == .localized {
                    collation = " COLLATE LOCALIZED"
                } else if comparator == .localizedStandard {
                    collation = " COLLATE LOCALIZED_STANDARD"
                } else {
                    return nil
                }
                #else
                return nil
                #endif
            }
        case .integer(let cases, _, _, _) where cases == nil:
            break
        case .number(let format) where format != .decimal:
            break
        default:
            return nil
        }
        return "\(value)\(collation) \(order == .forward ? "ASC" : "DESC")"
    }
}

extension JSONSchema {
    /// The relationship whose storage the top-level key `path` names, such as `_tags`: its holder's type, its name, and
    /// the schema of one target's id. `nil` for any other path.
    func reference(at path: JSONRepresentation.Path) -> (type: String, name: String, element: JSONSchema?)? {
        guard path.count == 1, let property: JSONSchema = schema(at: path) else { return nil }
        for case .keyword("reference", let values) in property.annotations {
            // Such as "Note.tags: References<Tag>".
            guard let declared: String = values.first, let dot = declared.firstIndex(of: "."), let colon = declared.range(of: ": ") else { return nil }
            let element: JSONSchema? = switch property.unwrapped {
            case .array(let items), .set(let items): items
            case let other: other
            }
            return (String(declared[..<dot]), String(declared[declared.index(after: dot)..<colon.lowerBound]), element)
        }
        return nil
    }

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
            case (.object(let properties, _), .key(let key)), (.cases(let properties, _), .key(let key)):
                guard let property: JSONSchema = properties.first(where: { $0.key == key })?.value else { return nil }
                schema = property
            case (.tuple(let items), .index(let index)):
                guard index < items.count else { return nil }
                schema = items[index]
            case (.dictionary(let values, _), .key):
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

extension JSONRepresentation.Path {
    /// The path as a quoted SQLite JSON path, such as `'$.rooms[0].name'`, or `nil` when a key holds `"`, which
    /// SQLite's paths cannot quote. A key of letters, digits and underscores is written bare, as an index's expression
    /// is.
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

extension JSONRepresentation.Path {
    /// The SQL value at this path of the JSON `document`, whose schema is `schema`: the document itself for no path,
    /// and otherwise read with `->>`, with a missing key `fetch` fills read as its fill. `nil` when a key holds `"`.
    ///
    /// Predicates, sorts and `@Indexed` indexes all read a property with this text, since SQLite uses an index on an
    /// expression only for a query that writes the same expression.
    func sql(on document: String, schema: JSONSchema?) -> String? {
        guard let location: String = sqlLiteral else { return nil }
        let value: String = isEmpty ? document : "\(document) ->> \(location)"
        guard let missing: String = schema?.missingValue(at: self) else { return value }
        return "COALESCE(\(value), \(missing))"
    }
}

extension String {
    /// This text as a quoted SQL string literal, such as `'it''s'`.
    var sqlLiteral: String {
        "'" + replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// This text as a quoted SQL name, such as `"Note.title"`.
    var sqlIdentifier: String {
        "\"" + replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
