import SwiftDiagnostics
public import SwiftSyntax
import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@Relationships`: turns `var notes: [Note]` into a property reading its storage, the same in a model and in a view,
/// with `$notes` reaching the values. See Relationships.md beside `Relationships.swift`.
///
/// ```swift
/// @Relationships(deleteRule: .cascade) var notes: [Note]
///
/// // inside `struct Folder`, expands to
/// var notes: [Note] { get { _notes.wrappedValue } }
/// private var _notes = Relationships<Note>()
/// private var _relationship_notes = _RelationshipStorage<_Relationship_notes>()
/// private enum _Relationship_notes: _RelationshipDescription {
///     typealias Holder = Folder
///     typealias Target = Note
///     static var name: String { "notes" }
///     static var isMany: Bool { true }
///     static var deleteRule: Relationship.DeleteRule { .cascade }
///     static var source: String? { nil }
/// }
/// var $notes: Relationships<Note> { _notes.held(by: self, from: _relationship_notes) }
/// ```
///
/// `_notes` is what a view sets, `_notes = folder.$notes`, and what it reads live. `_relationship_notes` is what
/// a model decodes its references into, and whose type carries the description into the holder's schema, so the
/// database knows the property before it has any value. `$notes` picks one by the holder's type: a model's is stamped
/// from its references and the description, and a view's is the storage as it was handed.
public struct RelationshipsMacro {}

extension RelationshipsMacro: AccessorMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingAccessorsOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AccessorDeclSyntax] {
        // The peer expansion reports a property that does not fit.
        guard let property: (name: String, target: String) = try? declaration.relationshipsProperty() else { return [] }
        return ["get { _\(raw: property.name).wrappedValue }"]
    }
}

extension RelationshipsMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        let property: (name: String, target: String) = try declaration.relationshipsProperty()
        let marker: String = "_Relationship_" + property.name

        // The arguments as written: `deleteRule: .cascade`, or `from:` with a key path to a property of the target,
        // such as `\Folder.notes`, or `\Contact.self`.
        var deleteRule: String = "nullify"
        var source: String?
        for argument in node.arguments?.as(LabeledExprListSyntax.self) ?? [] {
            switch argument.label?.text {
            case "deleteRule":
                guard let rule = argument.expression.as(MemberAccessExprSyntax.self)?.declName.baseName.text,
                      ["nullify", "cascade", "deleteOrphans"].contains(rule) else {
                    throw MacroExpansionErrorMessage("@Relationships' deleteRule is .nullify, .cascade or .deleteOrphans.")
                }
                deleteRule = rule
            case "from":
                guard let path = argument.expression.as(KeyPathExprSyntax.self), path.root?.trimmedDescription == property.target,
                      path.components.count == 1,
                      let name = path.components.first?.component.as(KeyPathPropertyComponentSyntax.self)?.declName.baseName.text else {
                    throw MacroExpansionErrorMessage("@Relationships' from: is a key path to a property of \(property.target), such as \\\(property.target).items, or \\\(property.target).self for its own other side.")
                }
                source = name
            default:
                throw MacroExpansionErrorMessage("@Relationships takes no \(argument.label.map { "\($0.text):" } ?? "unlabeled argument").")
            }
        }

        // The innermost type around the property holds it.
        let holder: String? = context.lexicalContext.lazy.compactMap { (scope: Syntax) -> String? in
            scope.as(StructDeclSyntax.self)?.name.text ?? scope.as(ClassDeclSyntax.self)?.name.text ?? scope.as(ActorDeclSyntax.self)?.name.text
        }.first
        guard let holder else {
            throw MacroExpansionErrorMessage("@Relationships must be on a property of a struct, class or actor.")
        }

        // `$notes` is as visible as the property, so whoever reads `notes` can hand its relationships to a view.
        let access: String = declaration.as(VariableDeclSyntax.self)?.modifiers
            .filter { ["public", "package", "internal", "fileprivate", "private"].contains($0.name.text) && $0.detail == nil }
            .map { $0.name.text + " " }.joined() ?? ""

        return [
            "private var _\(raw: property.name) = Relationships<\(raw: property.target)>()",
            "private var _relationship_\(raw: property.name) = _RelationshipStorage<\(raw: marker)>()",
            """
            private enum \(raw: marker): _RelationshipDescription {
                typealias Holder = \(raw: holder)
                typealias Target = \(raw: property.target)
                static var name: String { "\(raw: property.name)" }
                static var isMany: Bool { true }
                static var deleteRule: Relationship.DeleteRule { .\(raw: deleteRule) }
                static var source: String? { \(raw: source.map { "\"\($0)\"" } ?? "nil") }
            }
            """,
            """
            \(raw: access)var $\(raw: property.name): Relationships<\(raw: property.target)> {
                _\(raw: property.name).held(by: self, from: _relationship_\(raw: property.name))
            }
            """,
        ]
    }
}

private extension DeclSyntaxProtocol {
    /// The property `@Relationships` is attached to: its name and its target's type as written.
    ///
    /// - Throws: Unless it is one `var` of type `[Target]` with no initial value or accessors. A type naming the target
    ///   another way, such as `References<Note>`, `Note`, `Note?` or `[Note]?`, is refused with a Fix-It writing
    ///   `[Note]` in its place.
    func relationshipsProperty() throws -> (name: String, target: String) {
        guard let variable = self.as(VariableDeclSyntax.self), variable.bindingSpecifier.tokenKind == .keyword(.var),
              variable.bindings.count == 1, let binding = variable.bindings.first,
              let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else {
            throw MacroExpansionErrorMessage("@Relationships must be on a single var.")
        }
        guard binding.initializer == nil, binding.accessorBlock == nil else {
            throw MacroExpansionErrorMessage("@Relationships' property has no initial value or accessors: the database fills it.")
        }
        guard let type = binding.typeAnnotation?.type else {
            throw MacroExpansionErrorMessage("@Relationships' property needs its type, [Target], where Target is the type it points at.")
        }
        if let array = type.as(ArrayTypeSyntax.self) {
            return (name, array.element.trimmedDescription)
        }

        // The type does not fit: offer `[Target]` for the target it names, as `Note`, `Note?`, `[Note]?`,
        // `Reference<Note>` or `References<Note>`.
        var element: TypeSyntax = type
        if let wrapped = element.as(OptionalTypeSyntax.self)?.wrappedType ?? element.as(ImplicitlyUnwrappedOptionalTypeSyntax.self)?.wrappedType {
            element = wrapped
        }
        if let array = element.as(ArrayTypeSyntax.self) {
            element = array.element
        }
        if let generic = element.as(IdentifierTypeSyntax.self), ["Reference", "References", "Relationships"].contains(generic.name.text),
           let argument = generic.genericArgumentClause?.arguments.first {
            element = TypeSyntax(stringLiteral: argument.argument.trimmedDescription)
        }
        let offer: String = "[\(element.trimmedDescription)]"
        throw DiagnosticsError(diagnostics: [
            Diagnostic(node: type, message: MacroExpansionErrorMessage("@Relationships' property is \(offer), not \(type.trimmedDescription)."),
                       fixIts: [FixIt(message: MacroExpansionFixItMessage("Use \(offer)"),
                                      changes: [.replace(oldNode: Syntax(type), newNode: Syntax(TypeSyntax(stringLiteral: offer).with(\.trailingTrivia, type.trailingTrivia)))])]),
        ])
    }
}
