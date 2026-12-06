import SwiftDatabaseMacros
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

/// What `@Relationship` writes, and what it refuses.
struct RelationshipMacroTests {
    let macros: [String: MacroSpec] = ["Relationship": MacroSpec(type: RelationshipMacro.self)]

    func expect(_ source: String, expands expanded: String, diagnostics: [DiagnosticSpec] = [], sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        assertMacroExpansion(source, expandedSource: expanded, diagnostics: diagnostics, macroSpecs: macros, indentationWidth: .spaces(4)) { failure in
            Issue.record(Comment(rawValue: failure.message), sourceLocation: sourceLocation)
        }
    }

    @Test func aToManyWithARule() {
        expect(
            """
            struct Note {
                @Relationship(deleteRule: .cascade) var tags: [Reference<Tag>]
            }
            """,
            expands: """
            struct Note {
                var tags: [Reference<Tag>] {
                    get {
                        _tags.references
                    }
                }

                private var _tags = _RelationshipStorage<_Relationship_tags>()

                private enum _Relationship_tags: _RelationshipDescription {
                    typealias Holder = Note
                    typealias Target = Tag
                    static var name: String {
                        "tags"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .cascade
                    }
                }
            }
            """
        )
    }

    @Test func aToOneInANestedClassWithTheDefaultRule() {
        expect(
            """
            extension Library {
                final class Note {
                    @Relationship public var folder: Reference<Folder>?
                }
            }
            """,
            expands: """
            extension Library {
                final class Note {
                    public var folder: Reference<Folder>? {
                        get {
                            _folder.references.first
                        }
                    }

                    private var _folder = _RelationshipStorage<_Relationship_folder>()

                    private enum _Relationship_folder: _RelationshipDescription {
                        typealias Holder = Note
                        typealias Target = Folder
                        static var name: String {
                            "folder"
                        }
                        static var isMany: Bool {
                            false
                        }
                        static var deleteRule: Relationship.DeleteRule {
                            .nullify
                        }
                    }
                }
            }
            """
        )
    }

    @Test func itRefusesOtherProperties() {
        let message = "@Relationship's property is [Reference<Target>] or Reference<Target>?."
        expect(
            """
            struct Note {
                @Relationship var tags: [Tag.ID]
            }
            """,
            expands: """
            struct Note {
                var tags: [Tag.ID]
            }
            """,
            diagnostics: [DiagnosticSpec(message: message, line: 2, column: 5), DiagnosticSpec(message: message, line: 2, column: 5)]
        )
    }

    @Test func itRefusesAnInitialValue() {
        let message = "@Relationship's property has no initial value or accessors: the database fills it."
        expect(
            """
            struct Note {
                @Relationship var tags: [Reference<Tag>] = []
            }
            """,
            expands: """
            struct Note {
                var tags: [Reference<Tag>] = []
            }
            """,
            diagnostics: [DiagnosticSpec(message: message, line: 2, column: 5), DiagnosticSpec(message: message, line: 2, column: 5)]
        )
    }

    @Test func itRefusesAnInverse() {
        expect(
            """
            struct Note {
                @Relationship(inverse: \\Tag.notes) var tags: [Reference<Tag>]
            }
            """,
            expands: """
            struct Note {
                var tags: [Reference<Tag>] {
                    get {
                        _tags.references
                    }
                }
            }
            """,
            diagnostics: [DiagnosticSpec(message: "@Relationship takes only deleteRule:.", line: 2, column: 5)]
        )
    }

    @Test func itRefusesAPropertyOutsideAType() {
        expect(
            """
            @Relationship var tags: [Reference<Tag>]
            """,
            expands: """
            var tags: [Reference<Tag>] {
                get {
                    _tags.references
                }
            }
            """,
            diagnostics: [DiagnosticSpec(message: "@Relationship must be on a property of a struct, class or actor.", line: 1, column: 1)]
        )
    }
}
