import Foundation
import Versioning

/// A Foundation `Predicate` as an SQLite condition on stored JSON, read expression by expression with each one's Swift
/// type, so SQLite selects exactly the values `Predicate.evaluate` accepts, or the translation throws.
///
/// SQLite runs:
/// - stored properties of the value or of a list's element, through optional chaining, with a key `fetch` fills when
///   it is missing read as `fetch` fills it, and constants that encode as JSON.
/// - `==` and `!=` on any values, text as `String`'s `==` says and anything else by its JSON, except sets, whose JSON
///   has no order.
/// - `<`, `<=`, `>`, `>=` and a range's `contains` on numbers, `Date`s and text, which SQLite orders as Swift does.
/// - `&&`, `||`, `!`, `??` and the ternary.
/// - `+`, `-`, `*` and `-x` on integers and `Double`s, and `/` and `%` on integers, as Swift computes them wherever Swift
///   would not trap.
/// - `count` and `isEmpty` of text, a stored list or set, or a relationship.
/// - a stored list's `contains(_:)`, `contains(where:)` and `allSatisfy(_:)`, and a constant list's `contains(_:)`.
/// - `String`'s `contains(_:)`, `starts(with:)` and `localizedStandardContains(_:)`, through SQL functions that call
///   them, as `Connection.configure()` registers them.
/// - a `@Reference` property compared with `nil` or a value, by its id, as `$0.folder == nil`, its value's id, as
///   `$0.folder?.id == id`, and any stored property of its value, as `$0.folder?.name == "Inbox"`, and a
///   `@References` property's `contains(_:)` by id, `contains(where:)` and `allSatisfy(_:)` on its values, as
///   `$0.tags.contains { $0.name == "Rock" }`, and its `count` and `isEmpty`, each value read from its own row. A
///   relationship is named as it reads, as `$0.tags`, and found by reading its key path on a placeholder.
///
/// Anything else throws `DatabaseError.unsupportedPredicate` naming it, such as a computed property or a method.
struct PredicateSQL {
    /// The condition, for a `WHERE`: `1`, or `0` or `NULL`, which a `WHERE` takes alike. Every part below its top is
    /// `1` or `0`, never `NULL`, so `NOT` is always its opposite.
    private(set) var condition: String = ""
    /// The constants `condition` binds, in order.
    private(set) var arguments: [(any Sendable)?] = []
    /// The predicate's input type, such as `Note`, which each error names.
    private let input: Any.Type
    /// Where each variable's value is.
    fileprivate var scopes: [PredicateExpressions.VariableID: Scope] = [:]
    /// How many lists' elements are open, naming the next one's `e<depth>`.
    fileprivate var depth: Int = 0
    /// The top-level properties the predicate reads, by JSON key, and the relationships, by name, so a context can tell
    /// a view showing the values exactly when an edit may change which values those are.
    private(set) var properties: Set<String> = []
    /// The properties the predicate reads of each related type's values, by type name and JSON key, such as
    /// `["Tag": ["name"]]` for `$0.tags.contains { $0.name == "Rock" }`, so a context refreshes a view showing the
    /// values when one of those changes.
    private(set) var targets: [String: Set<String>] = [:]
    /// Each relationship paired with its other side, keyed by path, such as `"Note.tags"`, so a test for one id reads
    /// the references from the other side.
    private let relationships: [String: Relationship.Pairing]
    /// The zone the values are read in, as a condition on an `id` column, and what it binds.
    private let zone: (condition: String, arguments: [(any Sendable)?])
    /// Every registered type's schema, by name, for the related values a predicate reads.
    private let schemas: [String: JSONSchema]

    /// `predicate` as a condition on the JSON `document` holds, such as the `value` column, of a type whose schema
    /// `schemas` holds, among values in the zone `zone` names, whose relationships pair as `relationships` says.
    ///
    /// - Throws: `.unsupportedPredicate` naming the first part SQLite cannot run as Swift does.
    init<Input: Decodable>(
        _ predicate: Predicate<Input>, on document: String, schemas: [String: JSONSchema], relationships: [String: Relationship.Pairing],
        zone: (condition: String, arguments: [(any Sendable)?])
    ) throws(DatabaseError) {
        input = Input.self
        self.schemas = schemas
        self.relationships = relationships
        self.zone = zone
        let root: any Decodable.Type = Input.self
        scopes[predicate.variable.key] = Scope(path: { Self.path($0, on: root) }, prefix: [], document: document,
                                               schema: schemas[String(describing: Input.self)], target: nil)
        condition = try terms(of: predicate.expression).joined(separator: " AND ")
    }

    /// The path of what `keyPath` reads on a value of `root`, opened from a metatype a closure holds as
    /// `any Decodable.Type`.
    fileprivate static func path<Root: Decodable>(_ keyPath: AnyKeyPath, on root: Root.Type) -> JSONRepresentation.Path? {
        (keyPath as? PartialKeyPath<Root>).flatMap { JSONRepresentation.Path(keyPath: $0) }
    }
}

extension PredicateSQL {
    /// Where a variable's value is in SQL.
    fileprivate struct Scope {
        /// The path in the input's JSON of what a key path from the variable's value reads, or `nil` for a computed one.
        let path: (AnyKeyPath) -> JSONRepresentation.Path?
        /// The path of the variable's value in the input's JSON, which each read within it drops, such as `$.stops[0]`
        /// for an element of `stops`.
        let prefix: JSONRepresentation.Path
        /// The SQL holding the variable's value: the row's JSON, or an element `json_each` reads.
        let document: String
        /// The schema of the variable's value, for the keys `fetch` fills and the relationships.
        let schema: JSONSchema?
        /// The type name of a related value the variable is, such as `"Tag"`, or `nil` within the input's own value.
        let target: String?
    }

    /// A stored value an expression reads: the variable it starts from, and the key path from that variable's value.
    fileprivate typealias Read = (variable: PredicateExpressions.VariableID, keyPath: AnyKeyPath)

    /// `expression`'s value as SQL, which an operator can take as its operand without parentheses: a value, a call, or
    /// a parenthesized expression.
    fileprivate mutating func sql(_ expression: Any) throws(DatabaseError) -> String {
        guard let expression = expression as? any SQLExpression else { throw unsupported(expression) }
        return try expression.sql(in: &self)
    }

    /// The stored value `expression` reads, or `nil` when it reads none, such as a constant or a comparison.
    fileprivate mutating func read(_ expression: Any) -> Read? {
        (expression as? any SQLExpression)?.read(in: &self)
    }

    /// `expression`, a `Bool`, as a condition: `1` or `0`, never `NULL`. A stored `Bool` is true when it holds `true`.
    fileprivate mutating func condition(of expression: Any) throws(DatabaseError) -> String {
        if let read = read(expression) { return "(\(try sql(of: read)) IS 1)" }
        return try sql(expression)
    }

    /// `expression`, the predicate's own `Bool`, as the conditions a `WHERE` joins with `AND`, where `NULL` fails as `0`
    /// does: each side of an `&&` on its own, and an ordering bare, so an `@Indexed` property's index serves it.
    fileprivate mutating func terms(of expression: Any) throws(DatabaseError) -> [String] {
        if let both = expression as? any SQLConjunction { return try terms(of: both.lhs) + terms(of: both.rhs) }
        if let ordering = expression as? any SQLOrdering { return [try ordering.bareSQL(in: &self)] }
        return [try condition(of: expression)]
    }

    /// Where `read`'s value is stored: its variable's scope, and its path within the variable's value.
    fileprivate mutating func stored(_ read: Read) throws(DatabaseError) -> (scope: Scope, path: JSONRepresentation.Path) {
        guard let scope = scopes[read.variable], let path = scope.path(read.keyPath), path.starts(with: scope.prefix) else {
            throw unsupported(because: "reads \(type(of: read.keyPath).valueType) of \(type(of: read.keyPath).rootType), computed or recorded by its JSONDefaultable default")
        }
        // Each scope's path starts at its value's own JSON, the input's or a related value's, so its first key is the
        // property read.
        if case .key(let key)? = path.first {
            if let target = scope.target { targets[target, default: []].insert(key) } else { properties.insert(key) }
        }
        return (scope, JSONRepresentation.Path(path.dropFirst(scope.prefix.count)))
    }

    /// The SQL value of the stored value `read`, with a key `fetch` fills when it is missing read as `fetch` fills it.
    fileprivate mutating func sql(of read: Read) throws(DatabaseError) -> String {
        if let reference = try relatedValues(read)?.reference {
            throw unsupported(because: "reads the relationship \(reference.type).\(reference.name) other than by comparing its id, testing its values, or counting them")
        }
        let (scope, path) = try stored(read)
        guard let value: String = path.sql(on: scope.document, schema: scope.schema) else { throw unsupported(because: "reads a key holding \"") }
        return value
    }

    /// `json` as a constant: `NULL`, or a placeholder binding an integer, a number or text, and a list or object as its
    /// JSON text.
    fileprivate mutating func bind(_ json: JSONRepresentation) throws(DatabaseError) -> String {
        switch json {
        case .null:
            return "NULL"
        case .bool(let condition):
            arguments.append(Int64(condition ? 1 : 0))
        case .number(let text):
            // An integer binds exactly, since a `Double` rounds past 2^53.
            if let integer = Int64(text) { arguments.append(integer) } else if let number = Double(text) { arguments.append(number) } else {
                throw unsupported(because: "uses the number \(text), which SQLite cannot hold")
            }
        case .string(let text):
            arguments.append(text)
        case .array, .object:
            arguments.append(json.storedText)
            return "json(?)"
        }
        return "?"
    }

    /// Whether `lhs` and `rhs`, both of `type`, are equal, or are not without `isEqual`: text as `String`'s `==` says, a
    /// relationship by its target's id, and anything else by its JSON.
    fileprivate mutating func equality(_ lhs: Any, _ rhs: Any, of type: Any.Type, isEqual: Bool) throws(DatabaseError) -> String {
        for (side, other) in [(lhs, rhs), (rhs, lhs)] {
            guard let read = read(side), let reference = try relatedValues(read)?.reference else { continue }
            let constant: JSONRepresentation? = (other as? any SQLConstant)?.json
            // `$0.folder == folder` compares the value held by its id, as the database tells values apart. `$0.folder?.id`
            // reads the relationship too, compared with the id itself.
            if type is any RelatedValues.Type, constant != .null {
                guard let id: JSONRepresentation = constant?["id"], id != .null, let holds = condition(holding: reference, to: id) else {
                    throw unsupported(because: "compares \(reference.type).\(reference.name) with something other than nil or a constant value with an id")
                }
                return isEqual ? holds : "(NOT \(holds))"
            }
            if let id: JSONRepresentation = constant, id != .null, let holds = condition(holding: reference, to: id) {
                return isEqual ? holds : "(NOT \(holds))"
            }
            let isNil: Bool = (other as? any SQLConstant)?.json == .null
            // Built for each end the source can be, so `other` binds once for each.
            guard let rows = try Relationship.references(through: reference, where: { (otherID) throws(DatabaseError) in
                isNil ? "1" : "\(otherID) IS \(try sql(other))"
            }) else { throw unsupported(because: "compares the relationship \(reference.type).\(reference.name)") }
            // `== nil` holds no reference, and `!= id` holds none to `id`.
            return isEqual == isNil ? "(NOT \(rows.exists))" : rows.exists
        }
        guard !(Self.unwrapped(type) is any UnorderedCollection.Type) else {
            throw unsupported(because: "compares \(type) values, whose JSON lists their elements in no set order")
        }
        return "(\(try sql(lhs)) \(isEqual ? "IS" : "IS NOT") \(try sql(rhs))\(Self.collation(type)))"
    }

    /// Whether the value holds a reference through the relationship `reference` to the value whose id is `id`, or `nil`
    /// when nothing pairs it.
    ///
    /// Every value holding one is read at once, from the other end, which its index finds by `id`, rather than once for
    /// each value tested. That end is the one the pairing puts across from the source, or either end of a property
    /// that is its own other side. The source's end is checked too, since a one-sided reference's target, such as
    /// `{"id":"3","type":"Tag"}`, is the same from every property that refers to it.
    fileprivate mutating func condition(holding reference: (type: String, name: String), to id: JSONRepresentation) -> String? {
        guard let pairing: Relationship.Pairing = relationships["\(reference.type).\(reference.name)"] else { return nil }
        let isOneProperty: Bool = pairing.target == reference.type && pairing.inverse == reference.name
        let ends: [(near: String, far: String)] = isOneProperty ? [("source", "target"), ("target", "source")]
            : pairing.isSource ? [("source", "target")] : [("target", "source")]
        var conditions: [String] = []
        for (near, far) in ends {
            arguments += [pairing.target, pairing.inverse ?? "", id.text]
            arguments += zone.arguments
            // The zone's unqualified columns are the innermost ones, the reference's own.
            conditions.append(#""values".id IN (SELECT l.\#(near)_id FROM "references" AS l INDEXED BY references_\#(far) WHERE l.\#(far)_type = ? AND l.\#(far)_path = ? AND l.\#(far)_id = ? AND "#
                + #"\#(zone.condition) AND l.timestamp IS NOT NULL AND l.\#(near)_type = \#(reference.type.sqlLiteral) AND l.\#(near)_path = \#(reference.name.sqlLiteral))"#)
        }
        return "(" + conditions.joined(separator: " OR ") + ")"
    }

    /// `lhs` and `rhs`, numbers of `type`, combined by `symbol`: as integers for an integer type, and in floating point
    /// for a `Double`, so `2.0`, stored as `2`, stays a `Double`.
    fileprivate mutating func arithmetic(_ lhs: Any, _ symbol: String, _ rhs: Any, of type: Any.Type) throws(DatabaseError) -> String {
        if type is any BinaryInteger.Type { return "(\(try sql(lhs)) \(symbol) \(try sql(rhs)))" }
        // Only a `Double`, since SQLite computes in 64 bits, and a `Float` rounds each step to 32.
        guard type == Double.self, symbol != "/", symbol != "%" else {
            throw unsupported(because: "does arithmetic on \(type) values, which SQLite cannot do exactly as Swift does")
        }
        return "(CAST(\(try sql(lhs)) AS REAL) \(symbol) CAST(\(try sql(rhs)) AS REAL))"
    }

    /// Whether some element of the stored list `sequence`, of type `list`, or with `all` every one, meets `test`, which
    /// reads the element as `variable`.
    fileprivate mutating func elements(
        of sequence: Any, _ list: Any.Type, as variable: PredicateExpressions.VariableID, meet test: Any, all: Bool
    ) throws(DatabaseError) -> String {
        // `@References` values, read from their own rows, before anything reads a placeholder's first element, which
        // a model's always empty `References` has none of.
        if let read = read(sequence), let (reference, related) = try relatedValues(read) {
            return try targets(of: reference, holding: related, as: variable, meet: test, all: all)
        }
        /// The key path to a collection's first element, which every placeholder holds, to find where elements are stored.
        func firstElement<List: RandomAccessCollection>(of list: List.Type) -> AnyKeyPath { \List.first! }
        guard let read = read(sequence), let ordered = list as? any RandomAccessCollection.Type,
              let first = read.keyPath.appending(path: firstElement(of: ordered)) else {
            throw unsupported(because: "tests the elements of a \(list) that is not a stored list")
        }
        let (scope, path) = try stored(read)
        let prefix: JSONRepresentation.Path = scope.prefix + path + [.index(0)]
        let parent: (AnyKeyPath) -> JSONRepresentation.Path? = scope.path
        let elementPath: (AnyKeyPath) -> JSONRepresentation.Path? = { first.appending(path: $0).flatMap(parent) }
        let elements: String = try sql(of: read)
        let alias: String = "e\(depth)"
        depth += 1
        defer { depth -= 1 }
        let schema: JSONSchema? = switch scope.schema?.schema(at: path)?.unwrapped {
        case .array(let items)?, .set(let items)?: items
        default: nil
        }
        scopes[variable] = Scope(path: elementPath, prefix: prefix, document: "\(alias).value", schema: schema, target: scope.target)
        let met: String = try condition(of: test)
        return all
            ? "(NOT EXISTS (SELECT 1 FROM json_each(\(elements)) AS \(alias) WHERE NOT \(met)))"
            : "EXISTS (SELECT 1 FROM json_each(\(elements)) AS \(alias) WHERE \(met))"
    }

    /// Whether some value the relationship `reference` holds, or with `all` every one, meets `test`, which reads the
    /// value, of the list or optional type `related`, as `variable`, such as `$0.tags.contains { $0.name == "Rock" }`.
    ///
    /// Each value is read from its own row, so the test reads any of its stored properties, but not its own
    /// relationships. Every source is found at once, as a test for one id finds them: the values meeting the test, then
    /// the references to them from the other end, which its index finds by id. `allSatisfy` holds where no value fails
    /// the test, so it holds with no values at all, as in Swift. A reference to a value that is not there, as
    /// `References` leaves out, neither meets nor fails it.
    ///
    /// A test of the id alone, `contains { $0.id == id }`, reads no value: it holds where a reference to `id` does, as
    /// `contains(_:)` finds one.
    fileprivate mutating func targets(
        of reference: (type: String, name: String), holding related: any RelatedValues.Type,
        as variable: PredicateExpressions.VariableID, meet test: Any, all: Bool
    ) throws(DatabaseError) -> String {
        guard let pairing: Relationship.Pairing = relationships["\(reference.type).\(reference.name)"] else {
            throw unsupported(because: "tests the values of \(reference.type).\(reference.name), which nothing pairs")
        }
        let alias: String = "t\(depth)"
        depth += 1
        defer { depth -= 1 }
        let target: any Decodable.Type = related.target
        scopes[variable] = Scope(path: { Self.path($0, on: target) }, prefix: [], document: "\(alias).value", schema: schemas[pairing.target],
                                 target: pairing.target)
        if !all, let equal = test as? any SQLEquality {
            let sides: [(Any, Any)] = [(equal.lhs, equal.rhs), (equal.rhs, equal.lhs)]
            for (side, other) in sides {
                guard let element = self.read(side), element.variable == variable, related.readsID(element.keyPath),
                      let id: JSONRepresentation = (other as? any SQLConstant)?.json, id != .null,
                      let holds = condition(holding: reference, to: id) else { continue }
                return holds
            }
        }
        // The test's constants bind where the test is written, after the zone's, so they are taken out and put back.
        let start: Int = arguments.count
        let met: String = try condition(of: test)
        let tested: [(any Sendable)?] = Array(arguments[start...])
        arguments.removeSubrange(start...)
        let isOneProperty: Bool = pairing.target == reference.type && pairing.inverse == reference.name
        let ends: [(near: String, far: String)] = isOneProperty ? [("source", "target"), ("target", "source")]
            : pairing.isSource ? [("source", "target")] : [("target", "source")]
        var conditions: [String] = []
        for (near, far) in ends {
            arguments += [pairing.target, pairing.inverse ?? ""] + zone.arguments + zone.arguments + tested
            // The zone's unqualified columns are the innermost ones: the reference's, then the value's.
            conditions.append(#""values".id IN (SELECT l.\#(near)_id FROM "references" AS l INDEXED BY references_\#(far) WHERE l.\#(far)_type = ? AND l.\#(far)_path = ? AND "#
                + #"\#(zone.condition) AND l.timestamp IS NOT NULL AND l.\#(near)_type = \#(reference.type.sqlLiteral) AND l.\#(near)_path = \#(reference.name.sqlLiteral) "#
                + #"AND l.\#(far)_id IN (SELECT \#(alias).id FROM "values" AS \#(alias) WHERE \#(alias).type = \#(pairing.target.sqlLiteral) AND \#(zone.condition) "#
                + #"AND \#(alias).value IS NOT NULL AND \#(all ? "NOT " : "")\#(met)))"#)
        }
        let holds: String = "(" + conditions.joined(separator: " OR ") + ")"
        return all ? "(NOT \(holds))" : holds
    }

    /// What `transform` reads of the value the `@Reference` property `read` holds, read as `variable`, such as the
    /// `name` of `$0.folder?.name`: one value, from the newest reference, should two devices each have set one, or
    /// `NULL` when it holds none, as optional chaining gives `nil`.
    ///
    /// The value is read from its own row, so `transform` reads any of its stored properties, but not its own
    /// relationships. The source's end is found by its type, property and id, which its index serves, once for each
    /// value tested, as `count` reads a relationship.
    fileprivate mutating func held(_ read: Read, as variable: PredicateExpressions.VariableID, value transform: Any) throws(DatabaseError) -> String {
        guard let (reference, related) = try relatedValues(read), let pairing: Relationship.Pairing = relationships["\(reference.type).\(reference.name)"] else {
            throw unsupported(because: "reads through \(type(of: read.keyPath).valueType), which nothing pairs")
        }
        let alias: String = "t\(depth)"
        depth += 1
        defer { depth -= 1 }
        let target: any Decodable.Type = related.target
        scopes[variable] = Scope(path: { Self.path($0, on: target) }, prefix: [], document: "\(alias).value", schema: schemas[pairing.target],
                                 target: pairing.target)
        // The transform's constants bind once for each end, so they are taken out and put back.
        let start: Int = arguments.count
        let value: String = try sql(transform)
        let tested: [(any Sendable)?] = Array(arguments[start...])
        arguments.removeSubrange(start...)
        let isOneProperty: Bool = pairing.target == reference.type && pairing.inverse == reference.name
        let ends: [(near: String, far: String)] = isOneProperty ? [("source", "target"), ("target", "source")]
            : pairing.isSource ? [("source", "target")] : [("target", "source")]
        var values: [String] = []
        for (near, far) in ends {
            arguments += tested
            values.append(#"(SELECT \#(value) FROM "references" AS l INDEXED BY references_\#(near) JOIN "values" AS \#(alias) ON \#(alias).zone = l.zone "#
                + #"AND \#(alias).owner = l.owner AND \#(alias).type = \#(pairing.target.sqlLiteral) AND \#(alias).id = l.\#(far)_id "#
                + #"WHERE l.\#(near)_type = \#(reference.type.sqlLiteral) AND l.\#(near)_path = \#(reference.name.sqlLiteral) AND l.\#(near)_id = "values".id "#
                + #"AND l.zone = "values".zone AND l.owner = "values".owner AND l.timestamp IS NOT NULL AND \#(alias).value IS NOT NULL "#
                + #"ORDER BY l.timestamp DESC LIMIT 1)"#)
        }
        return values.count == 1 ? values[0] : "COALESCE(\(values.joined(separator: ", ")))"
    }

    /// Throws unless SQLite orders values of `type` as Swift's `<` does: numbers by value, `Date`s by time, and text
    /// with the `SWIFT` collation.
    fileprivate func requireOrder(of type: Any.Type) throws(DatabaseError) {
        let type: Any.Type = Self.unwrapped(type)
        guard type is any BinaryInteger.Type || type is any BinaryFloatingPoint.Type || type == Date.self || type == String.self else {
            throw unsupported(because: "orders \(type) values, which SQLite cannot order as their < does")
        }
    }

    /// `lhs` against `rhs`, two `Decimal`s, as `-1`, `0` or `1`, or `NULL` when either is missing, which
    /// `decimal_compare` works out from each one's exact text, since SQLite reads a stored `Decimal` as a `Double`,
    /// which rounds past 15 digits.
    fileprivate mutating func decimalComparison(_ lhs: Any, _ rhs: Any) throws(DatabaseError) -> String {
        var sides: [String] = []
        for side in [lhs, rhs] {
            if let read = read(side) {
                // The stored JSON number's own text, with `->` where every other read takes `->>`.
                let (scope, path) = try stored(read)
                guard let location: String = path.sqlLiteral else { throw unsupported(because: "reads a key holding \"") }
                sides.append(path.isEmpty ? scope.document : "(\(scope.document) -> \(location))")
            } else if case .number(let text)? = (side as? any SQLConstant)?.json {
                arguments.append(text)
                sides.append("?")
            } else {
                sides.append(try sql(side))
            }
        }
        return "decimal_compare(\(sides[0]), \(sides[1]))"
    }

    /// ` COLLATE SWIFT` for text, which then compares as `String` does, and nothing for anything else.
    fileprivate static func collation(_ type: Any.Type) -> String {
        unwrapped(type) == String.self ? " COLLATE SWIFT" : ""
    }

    /// The type an `Optional` of any depth wraps, or `type` itself.
    fileprivate static func unwrapped(_ type: Any.Type) -> Any.Type {
        (type as? any OptionalType.Type).map { unwrapped($0.wrappedType) } ?? type
    }

    /// The error for a predicate that uses `expression`, named by its type, such as `CollectionIndexSubscript`.
    fileprivate func unsupported(_ expression: Any) -> DatabaseError {
        unsupported(because: "uses \(String(describing: type(of: expression)).prefix { $0 != "<" })")
    }

    /// The error for a predicate that does what `reason` says.
    fileprivate func unsupported(because reason: String) -> DatabaseError {
        .unsupportedPredicate("A Predicate<\(input)> \(reason), which SQLite cannot run.")
    }
}

// MARK: - Expressions

/// A part of a Foundation predicate that SQLite can run.
private protocol SQLExpression {
    /// The stored value this reads, or `nil` when it reads none.
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read?
    /// This expression's value as SQL, binding its constants onto `query`'s arguments.
    func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String
}

extension SQLExpression {
    func read(in query: inout PredicateSQL) -> PredicateSQL.Read? { nil }

    /// The stored value this reads.
    func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard let read = read(in: &query) else { throw query.unsupported(self) }
        return try query.sql(of: read)
    }
}

/// An ordering, `<` and its kin or a range's `contains`, which is `NULL` when a value it orders is missing.
private protocol SQLOrdering: SQLExpression {
    /// This ordering as SQL, `NULL` when a value it orders is missing, which only the top of a `WHERE` takes as it
    /// takes `0`, and which an index on what it reads can serve there.
    func bareSQL(in query: inout PredicateSQL) throws(DatabaseError) -> String
}

extension SQLOrdering {
    /// This ordering as `1` or `0`: a missing value orders as false, never `NULL`.
    func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        "COALESCE(\(try bareSQL(in: &query)), 0)"
    }
}

/// An `&&`, whose sides the top of a `WHERE` takes as conditions of their own.
private protocol SQLConjunction {
    associatedtype LHS
    associatedtype RHS
    var lhs: LHS { get }
    var rhs: RHS { get }
}

/// The type a `@References` property, `[Tag]`, or a `@Reference` property, `Folder?`, reads as. A model holds no
/// references, so a predicate never reads the property's value: it finds the property by its key path, as reading it
/// on a placeholder reports, and tests its values, of the type `target`, through their references. A stored list or
/// optional of the same type reports no property, so it is read as stored.
private protocol RelatedValues {
    /// The type of the values it holds.
    static var target: any (Decodable & Identifiable).Type { get }
}

extension RelatedValues {
    /// Whether `keyPath`, from a value of `target`, reads its id, as `contains { $0.id == id }` and `$0.folder?.id == id`
    /// do, found by where each sits in its JSON, since `\Tag.id` and the requirement's `\Element.id` are different key
    /// paths to the same property.
    static func readsID(_ keyPath: AnyKeyPath) -> Bool {
        /// Whether `keyPath` reads the id, opened on the target's type.
        func readsID<Target: Decodable & Identifiable>(on target: Target.Type) -> Bool {
            guard let keyPath = keyPath as? PartialKeyPath<Target>, let path = JSONRepresentation.Path(keyPath: keyPath) else { return false }
            return path == JSONRepresentation.Path(keyPath: \Target.id)
        }
        return readsID(on: target)
    }

    /// The type and name of the property `keyPath`, from any value to one of this type, reads, as
    /// `relationshipEnd()` finds them, or `nil` for a stored property, or a key path from a type with no placeholder.
    static func end(of keyPath: AnyKeyPath) -> (type: String, path: String)? {
        /// The end of `keyPath`, opened on its root type.
        func end<Root: Decodable>(on root: Root.Type) -> (type: String, path: String)? {
            (keyPath as? KeyPath<Root, Self>)?.relationshipEnd()
        }
        guard let root = type(of: keyPath).rootType as? any Decodable.Type else { return nil }
        return end(on: root)
    }
}

extension Array: RelatedValues where Element: Decodable & Identifiable {
    fileprivate static var target: any (Decodable & Identifiable).Type { Element.self }
}

extension Optional: RelatedValues where Wrapped: Decodable & Identifiable {
    fileprivate static var target: any (Decodable & Identifiable).Type { Wrapped.self }
}

extension PredicateSQL {
    /// The `@References` or `@Reference` property `read` names, by its key path, with the type of its handle, or
    /// `nil` when `read` is no such property.
    ///
    /// - Throws: `.unsupportedPredicate` for one of a related value, whose test cannot find sources by the input's row,
    ///   and for one nothing pairs.
    /// The type `read` reads when it is a `@References` or `@Reference` property, without checking that a predicate may
    /// read it there, as `relatedValues(_:)` does.
    fileprivate func relationship(_ read: Read) -> (any RelatedValues.Type)? {
        guard let related = type(of: read.keyPath).valueType as? any RelatedValues.Type, related.end(of: read.keyPath) != nil else { return nil }
        return related
    }

    fileprivate mutating func relatedValues(_ read: Read) throws(DatabaseError) -> (reference: (type: String, name: String), related: any RelatedValues.Type)? {
        guard let related = type(of: read.keyPath).valueType as? any RelatedValues.Type, let end = related.end(of: read.keyPath) else { return nil }
        if let target = scopes[read.variable]?.target { throw unsupported(because: "reads the relationship \(target).\(end.path) of a related value") }
        guard relationships["\(end.type).\(end.path)"] != nil else { throw unsupported(because: "reads \(end.type).\(end.path), which nothing pairs") }
        properties.insert(end.path)
        return ((end.type, end.path), related)
    }
}

/// An `==`, whose sides a relationship's `contains(where:)` reads for a test of one id.
private protocol SQLEquality {
    associatedtype LHS
    associatedtype RHS
    var lhs: LHS { get }
    var rhs: RHS { get }
}

/// A constant, whose JSON a list's `contains` and a comparison with `nil` read.
private protocol SQLConstant {
    /// The constant as JSON, or `nil` when it does not encode.
    var json: JSONRepresentation? { get }
}

/// A type whose `count` and `isEmpty` SQLite reads: text by its characters, a stored list or set by its JSON array, and
/// a `@References` property by its references.
private protocol Counted {
    static var countKeyPath: AnyKeyPath? { get }
    static var isEmptyKeyPath: AnyKeyPath { get }
}

extension String: Counted {
    fileprivate static var countKeyPath: AnyKeyPath? { \String.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \String.isEmpty }
}

extension Array: Counted {
    fileprivate static var countKeyPath: AnyKeyPath? { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
}

extension Set: Counted {
    fileprivate static var countKeyPath: AnyKeyPath? { \Self.count }
    fileprivate static var isEmptyKeyPath: AnyKeyPath { \Self.isEmpty }
}



/// A collection whose JSON lists its elements in no set order, so two equal ones can differ as text.
private protocol UnorderedCollection {}

extension Set: UnorderedCollection {}

/// An `Optional`, so the type it wraps can be read from its metatype.
private protocol OptionalType {
    static var wrappedType: Any.Type { get }
}

extension Optional: OptionalType {
    fileprivate static var wrappedType: Any.Type { Wrapped.self }
}

/// A range expression, whose bounds a range's `contains` compares with.
private protocol SQLRange {
    var lowerBound: Any { get }
    var upperBound: Any { get }
    /// Whether the range holds its upper bound, as `a...b` does and `a..<b` does not.
    var isClosed: Bool { get }
}

private extension Optional {
    /// The value `keyPath` reads on the wrapped value, or `nil` when there is none, so a key path chains through an
    /// optional as `?.` does.
    subscript(chaining keyPath: PartialKeyPath<Wrapped>) -> Any? {
        map { $0[keyPath: keyPath] }
    }
}

extension PredicateExpressions.Variable: SQLExpression, SQLVariable {
    fileprivate func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        query.scopes[key] == nil ? nil : (key, \Output.self)
    }
}

/// A predicate's variable, such as `$0`, whose key a key path from it names.
private protocol SQLVariable {
    var key: PredicateExpressions.VariableID { get }
}

/// A key path read from a variable, such as `$1.id`, which needs no scope to tell what it reads.
private protocol SQLVariableKeyPath {
    /// The variable and the key path from its value, or `nil` when the root is not a variable.
    var variableRead: PredicateSQL.Read? { get }
}

extension PredicateExpressions.KeyPath: SQLVariableKeyPath {
    fileprivate var variableRead: PredicateSQL.Read? {
        (root as? any SQLVariable).map { ($0.key, keyPath as AnyKeyPath) }
    }
}

extension PredicateExpressions.KeyPath: SQLExpression {
    /// Whether this is the `count` or `isEmpty` of a ``Counted`` value, which SQLite counts rather than reads.
    private var isCounting: Bool {
        guard let counted = Root.Output.self as? any Counted.Type else { return false }
        return keyPath as AnyKeyPath == counted.countKeyPath || keyPath as AnyKeyPath == counted.isEmptyKeyPath
    }

    fileprivate func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        guard !isCounting, let root = query.read(root) else { return nil }
        return root.keyPath.appending(path: keyPath).map { (root.variable, $0) }
    }

    /// The stored value this reads, or the `count` or `isEmpty` of one.
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard isCounting, let counted = Root.Output.self as? any Counted.Type else {
            guard let read = read(in: &query) else { throw query.unsupported(because: "reads \(Output.self) from a value that is not stored") }
            return try query.sql(of: read)
        }
        let isEmpty: Bool = keyPath as AnyKeyPath == counted.isEmptyKeyPath
        guard let root = query.read(root) else { throw query.unsupported(because: "counts a \(Root.Output.self) that is not stored") }
        if let reference = try query.relatedValues(root)?.reference {
            // A condition of `1` always has SQL.
            let rows = Relationship.references(through: reference, where: { _ in "1" })!
            return isEmpty ? "(NOT \(rows.exists))" : rows.count
        }
        let value: String = try query.sql(of: root)
        // Characters, as `String.count` counts them, where SQLite's `length()` counts scalars.
        if Root.Output.self == String.self { return isEmpty ? "(\(value) IS '')" : "character_count(\(value))" }
        // A list missing from an older version's JSON reads as empty, as `fetch` fills it.
        let length: String = "COALESCE(json_array_length(\(value)), 0)"
        return isEmpty ? "(\(length) = 0)" : length
    }
}

extension PredicateExpressions.OptionalFlatMap: SQLExpression {
    /// Gives the transform's variable the wrapped value, read through the same JSON, and returns what `wrapped` reads.
    private func unwrap(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        guard let wrapped = query.read(wrapped), let scope = query.scopes[wrapped.variable] else { return nil }
        let parent: (AnyKeyPath) -> JSONRepresentation.Path? = scope.path
        query.scopes[variable.key] = PredicateSQL.Scope(
            path: { ($0 as? PartialKeyPath<Wrapped>).flatMap { wrapped.keyPath.appending(path: \Optional<Wrapped>.[chaining: $0]) }.flatMap(parent) },
            prefix: scope.prefix, document: scope.document, schema: scope.schema, target: scope.target
        )
        return wrapped
    }

    /// The `@Reference` property this chains through, such as `$0.folder`, or `nil` for a stored optional.
    private func relationship(in query: inout PredicateSQL) -> (read: PredicateSQL.Read, related: any RelatedValues.Type)? {
        guard let wrapped = query.read(wrapped), let related = query.relationship(wrapped) else { return nil }
        return (wrapped, related)
    }

    /// Optional chaining to a stored value, such as `$0.address?.city`, which reads `NULL` when `address` is `nil`, or
    /// to the id of the value a `@Reference` holds, `$0.folder?.id`, which reads the relationship itself, whose
    /// reference holds the id.
    fileprivate func read(in query: inout PredicateSQL) -> PredicateSQL.Read? {
        if let (held, related) = relationship(in: &query) {
            guard let (key, keyPath) = (transform as? any SQLVariableKeyPath)?.variableRead, key == variable.key, related.readsID(keyPath) else { return nil }
            return held
        }
        guard unwrap(in: &query) != nil else { return nil }
        return query.read(transform)
    }

    /// Optional chaining through a `@Reference` property, such as `$0.folder?.name`, which reads the value it holds,
    /// or to anything else, such as `$0.subtitle?.isEmpty`, `NULL` when the wrapped value is `nil`.
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        if let (held, _) = relationship(in: &query) { return try query.held(held, as: variable.key, value: transform) }
        if let read = read(in: &query) { return try query.sql(of: read) }
        guard let wrapped = unwrap(in: &query) else { throw query.unsupported(because: "chains through a \(Wrapped.self)? that is not stored") }
        return "CASE WHEN \(try query.sql(of: wrapped)) IS NULL THEN NULL ELSE \(try query.sql(transform)) END"
    }
}

extension PredicateExpressions.Value: SQLExpression, SQLConstant {
    fileprivate var json: JSONRepresentation? {
        if let condition = value as? Bool { return .bool(condition) }
        // A cast unwraps an optional, so `nil` would fail to cast to `Encodable`.
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional, mirror.children.isEmpty { return .null }
        guard let value = value as? any Encodable else { return nil }
        return try? JSONRepresentation(value)
    }

    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard let json else { throw query.unsupported(because: "uses a \(Output.self) constant that does not encode as JSON") }
        return try query.bind(json)
    }
}

extension PredicateExpressions.NilLiteral: SQLExpression, SQLConstant {
    fileprivate var json: JSONRepresentation? { .null }

    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String { "NULL" }
}

extension PredicateExpressions.Equal: SQLExpression, SQLEquality {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        try query.equality(lhs, rhs, of: LHS.Output.self, isEqual: true)
    }
}

extension PredicateExpressions.NotEqual: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        try query.equality(lhs, rhs, of: LHS.Output.self, isEqual: false)
    }
}

extension PredicateExpressions.Comparison: SQLOrdering {
    /// Matched by equality rather than a `switch`, so an operator Foundation adds is refused.
    fileprivate func bareSQL(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        let symbols: [(PredicateExpressions.ComparisonOperator, String)] = [(.lessThan, "<"), (.lessThanOrEqual, "<="), (.greaterThan, ">"), (.greaterThanOrEqual, ">=")]
        guard let symbol: String = symbols.first(where: { $0.0 == op })?.1 else { throw query.unsupported(self) }
        if PredicateSQL.unwrapped(LHS.Output.self) == Decimal.self {
            return "(\(try query.decimalComparison(lhs, rhs)) \(symbol) 0)"
        }
        try query.requireOrder(of: LHS.Output.self)
        return "(\(try query.sql(lhs)) \(symbol) \(try query.sql(rhs))\(PredicateSQL.collation(LHS.Output.self)))"
    }
}

extension PredicateExpressions.Conjunction: SQLExpression, SQLConjunction {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        "(\(try query.condition(of: lhs)) AND \(try query.condition(of: rhs)))"
    }
}

extension PredicateExpressions.Disjunction: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        "(\(try query.condition(of: lhs)) OR \(try query.condition(of: rhs)))"
    }
}

extension PredicateExpressions.Negation: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        "(NOT \(try query.condition(of: wrapped)))"
    }
}

extension PredicateExpressions.NilCoalesce: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        let value: String = try query.sql(lhs)
        let fallback: String = Output.self == Bool.self ? try query.condition(of: rhs) : try query.sql(rhs)
        return "COALESCE(\(value), \(fallback))"
    }
}

extension PredicateExpressions.Conditional: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        let test: String = try query.condition(of: test)
        guard Output.self == Bool.self else {
            return "CASE WHEN \(test) THEN \(try query.sql(trueBranch)) ELSE \(try query.sql(falseBranch)) END"
        }
        return "CASE WHEN \(test) THEN \(try query.condition(of: trueBranch)) ELSE \(try query.condition(of: falseBranch)) END"
    }
}

extension PredicateExpressions.Arithmetic: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        let symbols: [(PredicateExpressions.ArithmeticOperator, String)] = [(.add, "+"), (.subtract, "-"), (.multiply, "*")]
        guard let symbol: String = symbols.first(where: { $0.0 == op })?.1 else { throw query.unsupported(self) }
        return try query.arithmetic(lhs, symbol, rhs, of: Output.self)
    }
}

extension PredicateExpressions.IntDivision: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        try query.arithmetic(lhs, "/", rhs, of: Output.self)
    }
}

extension PredicateExpressions.IntRemainder: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        try query.arithmetic(lhs, "%", rhs, of: Output.self)
    }
}

extension PredicateExpressions.UnaryMinus: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard Output.self is any BinaryInteger.Type || Output.self == Double.self else { throw query.unsupported(self) }
        return "(- \(try query.sql(wrapped)))"
    }
}

extension PredicateExpressions.ClosedRange: SQLRange {
    fileprivate var lowerBound: Any { lower }
    fileprivate var upperBound: Any { upper }
    fileprivate var isClosed: Bool { true }
}

extension PredicateExpressions.Range: SQLRange {
    fileprivate var lowerBound: Any { lower }
    fileprivate var upperBound: Any { upper }
    fileprivate var isClosed: Bool { false }
}

extension PredicateExpressions.RangeExpressionContains: SQLOrdering {
    /// A range written in the predicate, such as `(1...5).contains($0.rank)`.
    fileprivate func bareSQL(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard let range = range as? any SQLRange else { throw query.unsupported(because: "tests a range it does not write out, such as a captured one") }
        try query.requireOrder(of: Element.Output.self)
        let collation: String = PredicateSQL.collation(Element.Output.self)
        let lower: String = "\(try query.sql(element)) >= \(try query.sql(range.lowerBound))\(collation)"
        let upper: String = "\(try query.sql(element)) \(range.isClosed ? "<=" : "<") \(try query.sql(range.upperBound))\(collation)"
        return "(\(lower) AND \(upper))"
    }
}

extension PredicateExpressions.SequenceContains: SQLExpression {
    /// A constant list holding a value, such as `ids.contains($0.id)`, as one `IN` whatever its length, or a stored list
    /// holding one, such as `$0.labels.contains("A")`.
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        let collation: String = PredicateSQL.collation(RHS.Output.self)
        if case .array(let constants)? = (sequence as? any SQLConstant)?.json {
            // `IN` never matches `NULL`, so a list holding `nil` tests for it on its own.
            let isNil: String = constants.contains(.null) ? "\(try query.sql(element)) IS NULL OR " : ""
            let value: String = try query.sql(element)
            return "(\(isNil)COALESCE(\(value)\(collation) IN (SELECT value FROM json_each(\(try query.bind(.array(constants))))), 0))"
        }
        guard let list = query.read(sequence) else { throw query.unsupported(because: "looks in a \(LHS.Output.self) that is neither stored nor constant") }
        // `@References` holds the values themselves, which `contains(_:)` finds by id alone, as the database tells
        // values apart, not by every property, which an unsaved edit could change.
        if let (reference, _) = try query.relatedValues(list) {
            guard let id: JSONRepresentation = (element as? any SQLConstant)?.json?["id"], id != .null,
                  let holds = query.condition(holding: reference, to: id) else {
                throw query.unsupported(because: "looks in \(reference.type).\(reference.name) for a value that is not a constant with an id")
            }
            return holds
        }
        let elements: String = try query.sql(of: list)
        let alias: String = "e\(query.depth)"
        return "EXISTS (SELECT 1 FROM json_each(\(elements)) AS \(alias) WHERE \(alias).value IS \(try query.sql(element))\(collation))"
    }
}

extension PredicateExpressions.SequenceContainsWhere: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        try query.elements(of: sequence, LHS.Output.self, as: variable.key, meet: test, all: false)
    }
}

extension PredicateExpressions.SequenceAllSatisfy: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        try query.elements(of: sequence, LHS.Output.self, as: variable.key, meet: test, all: true)
    }
}

extension PredicateExpressions.CollectionContainsCollection: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard Base.Output.self == String.self, Other.Output.self == String.self else { throw query.unsupported(self) }
        return "\(JSONFilter.StringMethod.contains.rawValue)(\(try query.sql(base)), \(try query.sql(other)))"
    }
}

extension PredicateExpressions.SequenceStartsWith: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard Base.Output.self == String.self, Prefix.Output.self == String.self else { throw query.unsupported(self) }
        return "\(JSONFilter.StringMethod.startsWith.rawValue)(\(try query.sql(base)), \(try query.sql(prefix)))"
    }
}

#if canImport(Darwin)
// Only Apple's Foundation has the expression, so only there can a predicate call the method.
extension PredicateExpressions.StringLocalizedStandardContains: SQLExpression {
    fileprivate func sql(in query: inout PredicateSQL) throws(DatabaseError) -> String {
        guard Root.Output.self == String.self, Other.Output.self == String.self else { throw query.unsupported(self) }
        return "\(JSONFilter.StringMethod.localizedStandardContains.rawValue)(\(try query.sql(root)), \(try query.sql(other)))"
    }
}
#endif
