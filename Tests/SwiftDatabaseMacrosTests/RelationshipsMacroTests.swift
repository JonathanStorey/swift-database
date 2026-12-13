import SwiftDatabaseMacros
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

/// What `@Relationships` writes, and what it refuses.
struct RelationshipsMacroTests {
    let macros: [String: MacroSpec] = ["Relationships": MacroSpec(type: RelationshipsMacro.self)]

    func expect(_ source: String, expands expanded: String, diagnostics: [DiagnosticSpec] = [], applying fixIts: [String]? = nil, fixed: String? = nil, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        assertMacroExpansion(source, expandedSource: expanded, diagnostics: diagnostics, macroSpecs: macros, applyFixIts: fixIts, fixedSource: fixed, indentationWidth: .spaces(4)) { failure in
            Issue.record(Comment(rawValue: failure.message), sourceLocation: sourceLocation)
        }
    }

    @Test func aPublicPropertyThatCascades() {
        expect(
            """
            public struct Folder {
                @Relationships(deleteRule: .cascade) public var notes: [Note]
            }
            """,
            expands: """
            public struct Folder {
                public var notes: [Note] {
                    get {
                        _notes.wrappedValue
                    }
                }

                private var _notes = Relationships<Note>()

                private var _relationship_notes = _RelationshipStorage<_Relationship_notes>()

                private enum _Relationship_notes: _RelationshipDescription {
                    typealias Holder = Folder
                    typealias Target = Note
                    static var name: String {
                        "notes"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .cascade
                    }
                    static var source: String? {
                        nil
                    }
                }

                public var $notes: Relationships<Note> {
                    _notes.held(by: self, from: _relationship_notes)
                }
            }
            """
        )
    }

    @Test func anAnsweringSideNamesItsSource() {
        expect(
            """
            struct Tag {
                @Relationships(from: \\Note.tags) var notes: [Note]
            }
            """,
            expands: """
            struct Tag {
                var notes: [Note] {
                    get {
                        _notes.wrappedValue
                    }
                }

                private var _notes = Relationships<Note>()

                private var _relationship_notes = _RelationshipStorage<_Relationship_notes>()

                private enum _Relationship_notes: _RelationshipDescription {
                    typealias Holder = Tag
                    typealias Target = Note
                    static var name: String {
                        "notes"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .nullify
                    }
                    static var source: String? {
                        "tags"
                    }
                }

                var $notes: Relationships<Note> {
                    _notes.held(by: self, from: _relationship_notes)
                }
            }
            """
        )
    }

    @Test func anotherShapeIsRefusedWithAFixIt() {
        expect(
            """
            struct Folder {
                @Relationships var notes: References<Note>
            }
            """,
            expands: """
            struct Folder {
                var notes: References<Note>
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "@Relationships' property is [Note], not References<Note>.", line: 2, column: 31,
                               fixIts: [FixItSpec(message: "Use [Note]")]),
            ],
            applying: ["Use [Note]"],
            fixed: """
            struct Folder {
                @Relationships var notes: [Note]
            }
            """
        )
    }
}
