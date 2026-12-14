import SwiftCompilerPlugin
import SwiftDiagnostics
public import SwiftSyntax
import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@References`: turns `var notes: [Note]` into a property reading its storage, the same in a model and in a view,
/// with `$notes` reaching the values. See References.md beside `References.swift`.
///
/// ```swift
/// @References(deleteRule: .cascade) var notes: [Note]
///
/// // inside `struct Folder`, expands to
/// var notes: [Note] { get { _notes.wrappedValue } }
/// private var _notes = References<Note>()
/// private var _relationship_notes = _RelationshipStorage<_Relationship_notes>()
/// private enum _Relationship_notes: _RelationshipDescription {
///     typealias Holder = Folder
///     typealias Target = Note
///     static var name: String { "notes" }
///     static var isMany: Bool { \(raw: isMany) }
///     static var deleteRule: Relationship.DeleteRule { .cascade }
///     static var source: String? { nil }
/// }
/// var $notes: References<Note> { _notes.held(by: self, from: _relationship_notes) }
/// ```
///
/// `_notes` is what a view sets, `_notes = folder.$notes`, and what it reads live. `_relationship_notes` is what
/// a model decodes its address into, and whose type carries the description into the holder's schema, so the database
/// knows the property before it has any value. `$notes` picks one by the holder's type: a model's is stamped with its
/// address and the description, and a view's is the storage as it was handed.
public struct ReferencesMacro {}

extension ReferencesMacro: AccessorMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingAccessorsOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AccessorDeclSyntax] {
        // The peer expansion reports a property that does not fit.
        guard let property: (name: String, target: String) = try? declaration.relationshipProperty(isMany: true) else { return [] }
        return ["get { _\(raw: property.name).wrappedValue }"]
    }
}

extension ReferencesMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        try peers(of: node, providingPeersOf: declaration, in: context, isMany: true)
    }

    /// The storage, marker, description and `$` property of a `@References` property, for `isMany`, or of a
    /// `@Reference` property, which differ only in their shape, their storage type and `isMany`.
    static func peers(
        of node: AttributeSyntax, providingPeersOf declaration: some DeclSyntaxProtocol, in context: some MacroExpansionContext, isMany: Bool
    ) throws -> [DeclSyntax] {
        let attribute: String = isMany ? "@References" : "@Reference"
        let possessive: String = isMany ? "@References'" : "@Reference's"
        let storage: String = isMany ? "References" : "Reference"
        let property: (name: String, target: String) = try declaration.relationshipProperty(isMany: isMany)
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
                    throw MacroExpansionErrorMessage("\(possessive) deleteRule is .nullify, .cascade or .deleteOrphans.")
                }
                deleteRule = rule
            case "from":
                guard let path = argument.expression.as(KeyPathExprSyntax.self), path.root?.trimmedDescription == property.target,
                      path.components.count == 1,
                      let name = path.components.first?.component.as(KeyPathPropertyComponentSyntax.self)?.declName.baseName.text else {
                    throw MacroExpansionErrorMessage("\(possessive) from: is a key path to a property of \(property.target), such as \\\(property.target).items, or \\\(property.target).self for its own other side.")
                }
                source = name
            default:
                throw MacroExpansionErrorMessage("\(attribute) takes no \(argument.label.map { "\($0.text):" } ?? "unlabeled argument").")
            }
        }

        // The innermost type around the property holds it.
        let holder: String? = context.lexicalContext.lazy.compactMap { (scope: Syntax) -> String? in
            scope.as(StructDeclSyntax.self)?.name.text ?? scope.as(ClassDeclSyntax.self)?.name.text ?? scope.as(ActorDeclSyntax.self)?.name.text
        }.first
        guard let holder else {
            throw MacroExpansionErrorMessage("\(attribute) must be on a property of a struct, class or actor.")
        }

        // `$notes` is as visible as the property, so whoever reads `notes` can hand its relationships to a view.
        let access: String = declaration.as(VariableDeclSyntax.self)?.modifiers
            .filter { ["public", "package", "internal", "fileprivate", "private"].contains($0.name.text) && $0.detail == nil }
            .map { $0.name.text + " " }.joined() ?? ""

        return [
            "private var _\(raw: property.name) = \(raw: storage)<\(raw: property.target)>()",
            "private var _relationship_\(raw: property.name) = _RelationshipStorage<\(raw: marker)>()",
            """
            private enum \(raw: marker): _RelationshipDescription {
                typealias Holder = \(raw: holder)
                typealias Target = \(raw: property.target)
                static var name: String { "\(raw: property.name)" }
                static var isMany: Bool { \(raw: isMany) }
                static var deleteRule: Relationship.DeleteRule { .\(raw: deleteRule) }
                static var source: String? { \(raw: source.map { "\"\($0)\"" } ?? "nil") }
                static var keyPath: PartialKeyPath<Holder> { \\Holder.\(raw: property.name) }
            }
            """,
            """
            \(raw: access)var $\(raw: property.name): \(raw: storage)<\(raw: property.target)> {
                _\(raw: property.name).held(by: self, from: _relationship_\(raw: property.name))
            }
            """,
        ]
    }
}

private extension DeclSyntaxProtocol {
    /// The property `@References`, for `isMany`, or `@Reference` is attached to: its name and its target's type
    /// as written.
    ///
    /// - Throws: Unless it is one `var` of type `[Target]`, for `isMany`, or `Target?`, with no initial value or
    ///   accessors. A type naming the target another way, such as `References<Note>`, `Note`, `Note?` or `[Note]?`, is
    ///   refused with a Fix-It writing the right shape in its place.
    func relationshipProperty(isMany: Bool) throws -> (name: String, target: String) {
        let attribute: String = isMany ? "@References" : "@Reference"
        let possessive: String = isMany ? "@References'" : "@Reference's"
        guard let variable = self.as(VariableDeclSyntax.self), variable.bindingSpecifier.tokenKind == .keyword(.var),
              variable.bindings.count == 1, let binding = variable.bindings.first,
              let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else {
            throw MacroExpansionErrorMessage("\(attribute) must be on a single var.")
        }
        guard binding.initializer == nil, binding.accessorBlock == nil else {
            throw MacroExpansionErrorMessage("\(possessive) property has no initial value or accessors: the database fills it.")
        }
        guard let type = binding.typeAnnotation?.type else {
            throw MacroExpansionErrorMessage("\(possessive) property needs its type, \(isMany ? "[Target]" : "Target?"), where Target is the type it points at.")
        }
        if isMany, let array = type.as(ArrayTypeSyntax.self) {
            return (name, array.element.trimmedDescription)
        }
        if !isMany, let optional = type.as(OptionalTypeSyntax.self), !optional.wrappedType.is(ArrayTypeSyntax.self) {
            return (name, optional.wrappedType.trimmedDescription)
        }

        // The type does not fit: offer the right shape for the target it names, as `Note`, `Note?`, `[Note]`,
        // `[Note]?`, `Reference<Note>` or `References<Note>`.
        var element: TypeSyntax = type
        if let wrapped = element.as(OptionalTypeSyntax.self)?.wrappedType ?? element.as(ImplicitlyUnwrappedOptionalTypeSyntax.self)?.wrappedType {
            element = wrapped
        }
        if let array = element.as(ArrayTypeSyntax.self) {
            element = array.element
        }
        if let generic = element.as(IdentifierTypeSyntax.self), ["Reference", "References"].contains(generic.name.text),
           let argument = generic.genericArgumentClause?.arguments.first {
            element = TypeSyntax(stringLiteral: argument.argument.trimmedDescription)
        }
        let offer: String = isMany ? "[\(element.trimmedDescription)]" : "\(element.trimmedDescription)?"
        throw DiagnosticsError(diagnostics: [
            Diagnostic(node: type, message: MacroExpansionErrorMessage("\(possessive) property is \(offer), not \(type.trimmedDescription)."),
                       fixIts: [FixIt(message: MacroExpansionFixItMessage("Use \(offer)"),
                                      changes: [.replace(oldNode: Syntax(type), newNode: Syntax(TypeSyntax(stringLiteral: offer).with(\.trailingTrivia, type.trailingTrivia)))])]),
        ])
    }
}

/// `@Reference`: turns `var folder: Folder?` into a property reading its storage, as `@References` does for a
/// list, with `$folder` a `Reference<Folder>` reaching the value.
///
/// ```swift
/// @Reference(from: \Folder.notes) var folder: Folder?
///
/// // inside `struct Note`, expands to
/// var folder: Folder? { get { _folder.wrappedValue } }
/// private var _folder = Reference<Folder>()
/// private var _relationship_folder = _RelationshipStorage<_Relationship_folder>()
/// private enum _Relationship_folder: _RelationshipDescription { … static var isMany: Bool { false } … }
/// var $folder: Reference<Folder> { _folder.held(by: self, from: _relationship_folder) }
/// ```
public struct ReferenceMacro {}

extension ReferenceMacro: AccessorMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingAccessorsOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AccessorDeclSyntax] {
        // The peer expansion reports a property that does not fit.
        guard let property: (name: String, target: String) = try? declaration.relationshipProperty(isMany: false) else { return [] }
        return ["get { _\(raw: property.name).wrappedValue }"]
    }
}

extension ReferenceMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        try ReferencesMacro.peers(of: node, providingPeersOf: declaration, in: context, isMany: false)
    }
}

@main
struct SwiftDatabaseMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [ReferencesMacro.self, ReferenceMacro.self]
}
