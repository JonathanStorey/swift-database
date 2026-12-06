import SwiftCompilerPlugin
public import SwiftSyntax
import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@Relationship`: turns `var tags: [Reference<Tag>]` or `var folder: Reference<Folder>?` into a read-only property
/// backed by a private stored `_tags`, whose type carries the relationship so it survives decoding and reaches the
/// schema.
///
/// ```swift
/// @Relationship(.oneToMany(inverse: "folder", deleteRule: .cascade)) var notes: [Reference<Note>]
///
/// // inside `struct Folder`, expands to
/// var notes: [Reference<Note>] { get { _notes.references } }
/// private var _notes = _RelationshipStorage<_Relationship_notes>()
/// private enum _Relationship_notes: _RelationshipDescription {
///     typealias Holder = Folder
///     typealias Target = Note
///     static var name: String { "notes" }
///     static var isMany: Bool { true }
///     static var kind: Relationship.Kind? { .oneToMany(inverse: "folder", deleteRule: .cascade) }
/// }
/// ```
///
/// The kind must fit the property, `.oneToMany` and `.manyToMany` on `[Reference<Target>]`, `.oneToOne` and
/// `.manyToOne` on `Reference<Target>?`, and name its inverse as a plain property name. Without a kind, the property is
/// a pointer.
public struct RelationshipMacro {}

extension RelationshipMacro: AccessorMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingAccessorsOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AccessorDeclSyntax] {
        let property: (name: String, target: String, isMany: Bool) = try declaration.relationshipProperty()
        return [property.isMany ? "get { _\(raw: property.name).references }" : "get { _\(raw: property.name).references.first }"]
    }
}

extension RelationshipMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        let property: (name: String, target: String, isMany: Bool) = try declaration.relationshipProperty()
        let marker: String = "_Relationship_" + property.name

        // The kind as written, such as `.oneToMany` or `.oneToMany(deleteRule: .cascade)`, which must fit the
        // property's shape, or none for a pointer.
        var kind: ExprSyntax = "nil"
        for argument in node.arguments?.as(LabeledExprListSyntax.self) ?? [] {
            guard argument.label == nil else {
                throw MacroExpansionErrorMessage("@Relationship takes only a kind, such as .oneToMany.")
            }
            if argument.expression.is(NilLiteralExprSyntax.self) { continue }
            let call: FunctionCallExprSyntax? = argument.expression.as(FunctionCallExprSyntax.self)
            guard let name = call?.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text,
                  ["oneToOne", "oneToMany", "manyToOne", "manyToMany"].contains(name) else {
                throw MacroExpansionErrorMessage("@Relationship's kind is .oneToOne, .oneToMany, .manyToOne or .manyToMany, naming its inverse, such as .manyToMany(inverse: \"notes\").")
            }
            let holdsMany: Bool = name == "oneToMany" || name == "manyToMany"
            guard holdsMany == property.isMany else {
                throw MacroExpansionErrorMessage(holdsMany
                    ? "@Relationship(.\(name)) holds many, so its property is [Reference<\(property.target)>]."
                    : "@Relationship(.\(name)) holds one, so its property is Reference<\(property.target)>?.")
            }
            // The inverse is a plain property name, written out, so that the schema records exactly what was declared.
            let inverse: StringLiteralExprSyntax? = call?.arguments.first(where: { $0.label?.text == "inverse" })?.expression.as(StringLiteralExprSyntax.self)
            let segments = inverse?.segments
            guard let segments, segments.count == 1, let text = segments.first?.as(StringSegmentSyntax.self)?.content.text,
                  let first = text.first, first == "_" || first.isLetter, text.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) else {
                throw MacroExpansionErrorMessage("@Relationship's inverse is the name of a property on \(property.target), written as a string, such as \"notes\".")
            }
            kind = argument.expression.trimmed
        }

        // The innermost type around the property holds it.
        let holder: String? = context.lexicalContext.lazy.compactMap { (scope: Syntax) -> String? in
            scope.as(StructDeclSyntax.self)?.name.text ?? scope.as(ClassDeclSyntax.self)?.name.text ?? scope.as(ActorDeclSyntax.self)?.name.text
        }.first
        guard let holder else {
            throw MacroExpansionErrorMessage("@Relationship must be on a property of a struct, class or actor.")
        }

        return [
            "private var _\(raw: property.name) = _RelationshipStorage<\(raw: marker)>()",
            """
            private enum \(raw: marker): _RelationshipDescription {
                typealias Holder = \(raw: holder)
                typealias Target = \(raw: property.target)
                static var name: String { "\(raw: property.name)" }
                static var isMany: Bool { \(raw: property.isMany) }
                static var kind: Relationship.Kind? { \(kind) }
            }
            """,
        ]
    }
}

private extension DeclSyntaxProtocol {
    /// The property `@Relationship` is attached to: its name, its target's type as written, and whether it holds many.
    ///
    /// - Throws: Unless it is one `var` with a type of `[Reference<Target>]` or `Reference<Target>?`, no initializer and
    ///   no accessors.
    func relationshipProperty() throws -> (name: String, target: String, isMany: Bool) {
        guard let variable = self.as(VariableDeclSyntax.self), variable.bindingSpecifier.tokenKind == .keyword(.var),
              variable.bindings.count == 1, let binding = variable.bindings.first,
              let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else {
            throw MacroExpansionErrorMessage("@Relationship must be on a single var.")
        }
        guard binding.initializer == nil, binding.accessorBlock == nil else {
            throw MacroExpansionErrorMessage("@Relationship's property has no initial value or accessors: the database fills it.")
        }
        let type: TypeSyntax? = binding.typeAnnotation?.type

        /// The `Target` of `Reference<Target>` or `SwiftDatabase.Reference<Target>`, as written.
        func target(of type: TypeSyntax) -> String? {
            let generic: GenericArgumentClauseSyntax?
            if let identifier = type.as(IdentifierTypeSyntax.self), identifier.name.text == "Reference" {
                generic = identifier.genericArgumentClause
            } else if let member = type.as(MemberTypeSyntax.self), member.name.text == "Reference" {
                generic = member.genericArgumentClause
            } else {
                return nil
            }
            guard let arguments = generic?.arguments, arguments.count == 1, let argument = arguments.first else { return nil }
            return argument.argument.trimmedDescription
        }

        if let element = type?.as(ArrayTypeSyntax.self)?.element, let target = target(of: element) {
            return (name, target, true)
        }
        if let wrapped = type?.as(OptionalTypeSyntax.self)?.wrappedType, let target = target(of: wrapped) {
            return (name, target, false)
        }
        throw MacroExpansionErrorMessage("@Relationship's property is [Reference<Target>] or Reference<Target>?.")
    }
}

@main
struct SwiftDatabaseMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [RelationshipMacro.self]
}
