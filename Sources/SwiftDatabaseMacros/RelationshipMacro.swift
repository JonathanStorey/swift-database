import SwiftCompilerPlugin
public import SwiftSyntax
import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@Relationship`: turns `var tags: [Reference<Tag>]` or `var folder: Reference<Folder>?` into a read-only property
/// backed by a stored `_tags`, whose type carries the relationship so it survives decoding and reaches the schema.
///
/// ```swift
/// @Relationship(deleteRule: .cascade, inverse: \Tag.notes) var tags: [Reference<Tag>]
///
/// // expands to
/// var tags: [Reference<Tag>] { get { _tags.references } }
/// var _tags = _RelationshipStorage<_Relationship_tags>()
/// enum _Relationship_tags: _RelationshipDescription {
///     typealias Target = Tag
///     static var name: String { "tags" }
///     static var isMany: Bool { true }
///     static var inverse: String? { "notes" }
///     static var deleteRule: Relationship.DeleteRule { .cascade }
///     static func _checkInverse() { _relationshipInverse(\Tag.notes, of: Note.self) }
/// }
/// var $tags: Reference<Tag>.Destination { _tags.destination }
/// ```
///
/// The inverse check makes the compiler confirm that `\Tag.notes` exists and points back at the holder, as
/// `[Reference<Note>]` or `Reference<Note>?`.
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

        // The arguments, as written. A missing delete rule is the default, and a missing or `nil` inverse makes a
        // one-sided pointer.
        var deleteRule: ExprSyntax = ".nullify"
        var inverse: KeyPathExprSyntax?
        for argument in node.arguments?.as(LabeledExprListSyntax.self) ?? [] {
            switch argument.label?.text {
            case "deleteRule":
                deleteRule = argument.expression
            case "inverse":
                if argument.expression.is(NilLiteralExprSyntax.self) { continue }
                guard let keyPath = argument.expression.as(KeyPathExprSyntax.self) else {
                    throw MacroExpansionErrorMessage("@Relationship's inverse must be a key path such as \\Tag.notes.")
                }
                inverse = keyPath
            default:
                throw MacroExpansionErrorMessage("@Relationship takes only deleteRule: and inverse:.")
            }
        }

        // The inverse's property name, such as "notes", and the check that it points back at the holder. The key path
        // must name its type and one property, since the check needs both.
        var inverseName: String = "nil"
        var inverseCheck: String = ""
        if let inverse {
            guard inverse.root != nil, inverse.components.count == 1,
                  let component = inverse.components.first?.component.as(KeyPathPropertyComponentSyntax.self) else {
                throw MacroExpansionErrorMessage("@Relationship's inverse must name a type and one of its properties, such as \\Tag.notes.")
            }
            // The innermost type or extension around the property is the holder.
            let holder: String? = context.lexicalContext.lazy.compactMap { (scope: Syntax) -> String? in
                if let type = scope.as(StructDeclSyntax.self) { return type.name.text }
                if let type = scope.as(ClassDeclSyntax.self) { return type.name.text }
                if let type = scope.as(ActorDeclSyntax.self) { return type.name.text }
                if let type = scope.as(EnumDeclSyntax.self) { return type.name.text }
                if let type = scope.as(ExtensionDeclSyntax.self) { return type.extendedType.trimmedDescription }
                return nil
            }.first
            guard let holder else {
                throw MacroExpansionErrorMessage("@Relationship must be on a property of a type.")
            }
            inverseName = "\"\(component.declName.baseName.text)\""
            inverseCheck = "\nstatic func _checkInverse() { _relationshipInverse(\(inverse.trimmedDescription), of: \(holder).self) }"
        }

        // `$tags` has the property's own access level.
        let access: String = declaration.as(VariableDeclSyntax.self)?.modifiers
            .filter { ["public", "package", "internal", "fileprivate", "private"].contains($0.name.text) && $0.detail == nil }
            .map { $0.name.text + " " }
            .joined() ?? ""

        return [
            "var _\(raw: property.name) = _RelationshipStorage<\(raw: marker)>()",
            """
            enum \(raw: marker): _RelationshipDescription {
                typealias Target = \(raw: property.target)
                static var name: String { "\(raw: property.name)" }
                static var isMany: Bool { \(raw: property.isMany) }
                static var inverse: String? { \(raw: inverseName) }
                static var deleteRule: Relationship.DeleteRule { \(deleteRule.trimmed) }\(raw: inverseCheck)
            }
            """,
            "\(raw: access)var $\(raw: property.name): Reference<\(raw: property.target)>.Destination { _\(raw: property.name).destination }",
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
