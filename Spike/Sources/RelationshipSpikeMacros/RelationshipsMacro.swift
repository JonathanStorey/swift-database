import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxMacros

/// `@Relationships(deleteAction:) var children: [Child]`, the same in a model and in a View: stored `_children`,
/// `children` reading it, and `$children`, which a model stamps with its id, the name and the rule, and a View
/// leaves as it was handed in.
public struct RelationshipsMacro: AccessorMacro, PeerMacro {
    struct Parts { var name: String; var element: String; var rule: String }

    static func parts(of node: AttributeSyntax, _ declaration: some SyntaxProtocol) -> Parts? {
        guard let variable = declaration.as(VariableDeclSyntax.self), let binding = variable.bindings.first,
              let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
              let array = binding.typeAnnotation?.type.as(ArrayTypeSyntax.self) else { return nil }
        let rule: String = node.arguments?.as(LabeledExprListSyntax.self)?
            .first { $0.label?.text == "deleteAction" }?.expression.trimmedDescription ?? "nil"
        return Parts(name: name, element: array.element.trimmedDescription, rule: rule)
    }

    public static func expansion(of node: AttributeSyntax, providingAccessorsOf declaration: some DeclSyntaxProtocol,
                                 in context: some MacroExpansionContext) throws -> [AccessorDeclSyntax] {
        guard let parts = parts(of: node, declaration) else { return [] }
        return ["get { _\(raw: parts.name).wrappedValue }"]
    }

    public static func expansion(of node: AttributeSyntax, providingPeersOf declaration: some DeclSyntaxProtocol,
                                 in context: some MacroExpansionContext) throws -> [DeclSyntax] {
        guard let parts = parts(of: node, declaration) else { return [] }
        // The enclosing type, which the description names as the holder.
        let holder: String = context.lexicalContext.lazy.compactMap { (syntax: Syntax) -> String? in
            if let type = syntax.as(StructDeclSyntax.self) { return type.name.text }
            if let type = syntax.as(ClassDeclSyntax.self) { return type.name.text }
            if let type = syntax.as(ExtensionDeclSyntax.self) { return type.extendedType.trimmedDescription }
            return nil
        }.first ?? "Never"
        let name: String = parts.name, element: String = parts.element
        let rule: String = parts.rule == "nil" ? ".nullify" : parts.rule
        return [
            "var _\(raw: name): Relationships<\(raw: element)> = Relationships<\(raw: element)>()",
            "var _\(raw: name)_relationship: _Relationship<_\(raw: name)_Description> = _Relationship<_\(raw: name)_Description>()",
            """
            enum _\(raw: name)_Description: RelationshipDescription {
                typealias Holder = \(raw: holder)
                typealias Target = \(raw: element)
                static let name: String = "\(raw: name)"
                static let deleteAction: DeleteAction = \(raw: rule)
            }
            """,
            """
            var $\(raw: name): Relationships<\(raw: element)> {
                _\(raw: name).held(by: self, as: _\(raw: name)_Description.self)
            }
            """,
        ]
    }
}

@main struct Plugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [RelationshipsMacro.self]
}
