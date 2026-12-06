import SwiftCompilerPlugin
public import SwiftSyntax
import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@Relationship`: turns `var tags: [Reference<Tag>]` or `var folder: Reference<Folder>?` into a read-only property
/// backed by a private stored `_tags`, whose type carries the relationship so it survives decoding and reaches the
/// schema.
///
/// ```swift
/// @Relationship(target: Note.self, deleteRule: .cascade) var notes: [Reference<Note>]
///
/// // inside `struct Folder`, expands to
/// var notes: [Reference<Note>] { get { _notes.references } }
/// private var _notes = _RelationshipStorage<_Relationship_notes>()
/// private enum _Relationship_notes: _RelationshipDescription {
///     typealias Holder = Folder
///     typealias Target = Note
///     static var name: String { "notes" }
///     static var isMany: Bool { true }
///     static var deleteRule: Relationship.DeleteRule { .cascade }
///     static var source: String? { nil }
/// }
/// ```
///
/// `target` must be the type in the property's `Reference`, and `deleteRule` is written as `.nullify`, `.cascade` or
/// `.deny`. `source` is a key path to a property of that type, such as `\Folder.notes`, or `\Contact.self` for a
/// property that is its own other side.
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

        // The arguments as written: `target: Note.self` with an optional `deleteRule: .cascade`, or `source:` with a
        // key path to a property of the target, such as `\Folder.notes`, or `\Contact.self`.
        var deleteRule: String = "nullify"
        var source: String?
        let arguments: LabeledExprListSyntax = node.arguments?.as(LabeledExprListSyntax.self) ?? []
        for argument in arguments {
            switch argument.label?.text {
            case "target":
                guard let type = argument.expression.as(MemberAccessExprSyntax.self), type.declName.baseName.text == "self",
                      type.base?.trimmedDescription == property.target else {
                    throw MacroExpansionErrorMessage("@Relationship's target is \(property.target).self, the type its property points at.")
                }
            case "deleteRule":
                guard let rule = argument.expression.as(MemberAccessExprSyntax.self)?.declName.baseName.text,
                      ["nullify", "cascade", "deny"].contains(rule) else {
                    throw MacroExpansionErrorMessage("@Relationship's deleteRule is .nullify, .cascade or .deny.")
                }
                deleteRule = rule
            case "source":
                guard let path = argument.expression.as(KeyPathExprSyntax.self), path.root?.trimmedDescription == property.target,
                      path.components.count == 1,
                      let name = path.components.first?.component.as(KeyPathPropertyComponentSyntax.self)?.declName.baseName.text else {
                    throw MacroExpansionErrorMessage("@Relationship's source is a key path to a property of \(property.target), such as \\\(property.target).items, or \\\(property.target).self for its own other side.")
                }
                source = name
            default:
                throw MacroExpansionErrorMessage("@Relationship takes target: or source:, such as @Relationship(target: \(property.target).self).")
            }
        }
        guard arguments.contains(where: { $0.label?.text == "target" || $0.label?.text == "source" }) else {
            throw MacroExpansionErrorMessage("@Relationship takes target: or source:, such as @Relationship(target: \(property.target).self).")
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
                static var deleteRule: Relationship.DeleteRule { .\(raw: deleteRule) }
                static var source: String? { \(raw: source.map { "\"\($0)\"" } ?? "nil") }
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
