import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxMacros

/// `@Relationships(deleteAction:) var children: [Child]` becomes an always-empty computed `children` plus a peer
/// `$children: Relationships<Child>` that carries the holder's id, the property name and the rule, all static.
public struct RelationshipsMacro: AccessorMacro, PeerMacro {
    struct Parts { var name: String; var element: String; var rule: String }

    static func parts(of node: AttributeSyntax, _ declaration: some SyntaxProtocol) -> Parts? {
        guard let variable = declaration.as(VariableDeclSyntax.self), let binding = variable.bindings.first,
              let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
              let array = binding.typeAnnotation?.type.as(ArrayTypeSyntax.self) else { return nil }
        let rule: String = node.arguments?.as(LabeledExprListSyntax.self)?
            .first { $0.label?.text == "deleteAction" }?.expression.trimmedDescription ?? ".nullify"
        return Parts(name: name, element: array.element.trimmedDescription, rule: rule)
    }

    public static func expansion(of node: AttributeSyntax, providingAccessorsOf declaration: some DeclSyntaxProtocol,
                                 in context: some MacroExpansionContext) throws -> [AccessorDeclSyntax] {
        guard parts(of: node, declaration) != nil else { return [] }
        return ["get { [] }"]
    }

    public static func expansion(of node: AttributeSyntax, providingPeersOf declaration: some DeclSyntaxProtocol,
                                 in context: some MacroExpansionContext) throws -> [DeclSyntax] {
        guard let parts = parts(of: node, declaration) else { return [] }
        return ["""
        var $\(raw: parts.name): Relationships<\(raw: parts.element)> {
            Relationships(deleteAction: \(raw: parts.rule), holder: String(describing: id), name: "\(raw: parts.name)")
        }
        """]
    }
}

@main struct Plugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [RelationshipsMacro.self]
}
