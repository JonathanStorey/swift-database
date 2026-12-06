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

    @Test func aOneToManyThatCascades() {
        expect(
            """
            struct Folder {
                @Relationship(.oneToMany(inverse: "folder", deleteRule: .cascade)) var notes: [Reference<Note>]
            }
            """,
            expands: """
            struct Folder {
                var notes: [Reference<Note>] {
                    get {
                        _notes.references
                    }
                }

                private var _notes = _RelationshipStorage<_Relationship_notes>()

                private enum _Relationship_notes: _RelationshipDescription {
                    typealias Holder = Folder
                    typealias Target = Note
                    static var name: String {
                        "notes"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var kind: Relationship.Kind? {
                        .oneToMany(inverse: "folder", deleteRule: .cascade)
                    }
                }
            }
            """
        )
    }

    @Test func aManyToOneInANestedClass() {
        expect(
            """
            extension Library {
                final class Note {
                    @Relationship(.manyToOne(inverse: "notes")) public var folder: Reference<Folder>?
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
                        static var kind: Relationship.Kind? {
                            .manyToOne(inverse: "notes")
                        }
                    }
                }
            }
            """
        )
    }

    @Test func aPointerHasNoKind() {
        expect(
            """
            struct Note {
                @Relationship var related: [Reference<Note>]
            }
            """,
            expands: """
            struct Note {
                var related: [Reference<Note>] {
                    get {
                        _related.references
                    }
                }

                private var _related = _RelationshipStorage<_Relationship_related>()

                private enum _Relationship_related: _RelationshipDescription {
                    typealias Holder = Note
                    typealias Target = Note
                    static var name: String {
                        "related"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var kind: Relationship.Kind? {
                        nil
                    }
                }
            }
            """
        )
    }

    @Test func aKindMustFitTheProperty() {
        expect(
            """
            struct Note {
                @Relationship(.manyToMany(inverse: "notes")) var folder: Reference<Folder>?
            }
            """,
            expands: """
            struct Note {
                var folder: Reference<Folder>? {
                    get {
                        _folder.references.first
                    }
                }
            }
            """,
            diagnostics: [DiagnosticSpec(message: "@Relationship(.manyToMany) holds many, so its property is [Reference<Folder>].", line: 2, column: 5)]
        )
        expect(
            """
            struct Note {
                @Relationship(.manyToOne(inverse: "notes")) var tags: [Reference<Tag>]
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
            diagnostics: [DiagnosticSpec(message: "@Relationship(.manyToOne) holds one, so its property is Reference<Tag>?.", line: 2, column: 5)]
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

    @Test func itRefusesOtherArguments() {
        let expanded = """
            struct Note {
                var tags: [Reference<Tag>] {
                    get {
                        _tags.references
                    }
                }
            }
            """
        expect(
            """
            struct Note {
                @Relationship(inverse: \\Tag.notes) var tags: [Reference<Tag>]
            }
            """,
            expands: expanded,
            diagnostics: [DiagnosticSpec(message: "@Relationship takes only a kind, such as .oneToMany.", line: 2, column: 5)]
        )
        expect(
            """
            struct Note {
                @Relationship(kind) var tags: [Reference<Tag>]
            }
            """,
            expands: expanded,
            diagnostics: [DiagnosticSpec(message: "@Relationship's kind is .oneToOne, .oneToMany, .manyToOne or .manyToMany, naming its inverse, such as .manyToMany(inverse: \"notes\").", line: 2, column: 5)]
        )
        expect(
            """
            struct Note {
                @Relationship(.manyToMany) var tags: [Reference<Tag>]
            }
            """,
            expands: expanded,
            diagnostics: [DiagnosticSpec(message: "@Relationship's kind is .oneToOne, .oneToMany, .manyToOne or .manyToMany, naming its inverse, such as .manyToMany(inverse: \"notes\").", line: 2, column: 5)]
        )
        expect(
            """
            struct Note {
                @Relationship(.manyToMany(inverse: "Tag.notes")) var tags: [Reference<Tag>]
            }
            """,
            expands: expanded,
            diagnostics: [DiagnosticSpec(message: "@Relationship's inverse is the name of a property on Tag, written as a string, such as \"notes\".", line: 2, column: 5)]
        )
        expect(
            """
            struct Note {
                @Relationship(.manyToMany(inverse: name)) var tags: [Reference<Tag>]
            }
            """,
            expands: expanded,
            diagnostics: [DiagnosticSpec(message: "@Relationship's inverse is the name of a property on Tag, written as a string, such as \"notes\".", line: 2, column: 5)]
        )
        expect(
            """
            struct Note {
                @Relationship(.manyToMany(inverse: "no\\(tes)")) var tags: [Reference<Tag>]
            }
            """,
            expands: expanded,
            diagnostics: [DiagnosticSpec(message: "@Relationship's inverse is the name of a property on Tag, written as a string, such as \"notes\".", line: 2, column: 5)]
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
