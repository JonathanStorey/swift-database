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

    @Test func aTargetThatCascades() {
        expect(
            """
            struct Folder {
                @Relationship(target: Note.self, deleteRule: .cascade) var notes: [Reference<Note>]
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
                    static var deleteRule: Relationship.DeleteRule {
                        .cascade
                    }
                    static var source: String? {
                        nil
                    }
                }
            }
            """
        )
    }

    @Test func aSourceInANestedClass() {
        expect(
            """
            extension Library {
                final class Note {
                    @Relationship(source: \\Folder.notes) public var folder: Reference<Folder>?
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
                        static var source: String? {
                            "notes"
                        }
                    }
                }
            }
            """
        )
    }

    @Test func aSourceOfItselfIsItsOwnOtherSide() {
        expect(
            """
            struct Contact {
                @Relationship(source: \\Contact.self) var friends: [Reference<Contact>]
            }
            """,
            expands: """
            struct Contact {
                var friends: [Reference<Contact>] {
                    get {
                        _friends.references
                    }
                }

                private var _friends = _RelationshipStorage<_Relationship_friends>()

                private enum _Relationship_friends: _RelationshipDescription {
                    typealias Holder = Contact
                    typealias Target = Contact
                    static var name: String {
                        "friends"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .nullify
                    }
                    static var source: String? {
                        "self"
                    }
                }
            }
            """
        )
    }

    @Test func itRefusesArgumentsThatDoNotFit() {
        let expanded = """
            struct Note {
                var tags: [Reference<Tag>] {
                    get {
                        _tags.references
                    }
                }
            }
            """
        for (attribute, message) in [
            ("@Relationship(target: Folder.self)", "@Relationship's target is Tag.self, the type its property points at."),
            ("@Relationship(target: Tag.self, deleteRule: rule)", "@Relationship's deleteRule is .nullify, .cascade or .deny."),
            ("@Relationship(source: \\Folder.notes)", "@Relationship's source is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@Relationship(source: \\Tag.notes.first)", "@Relationship's source is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@Relationship(inverse: \\Tag.notes)", "@Relationship takes target: or source:, such as @Relationship(target: Tag.self)."),
            ("@Relationship", "@Relationship takes target: or source:, such as @Relationship(target: Tag.self)."),
        ] {
            expect(
                """
                struct Note {
                    \(attribute) var tags: [Reference<Tag>]
                }
                """,
                expands: expanded,
                diagnostics: [DiagnosticSpec(message: message, line: 2, column: 5)]
            )
        }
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

    @Test func itRefusesAPropertyOutsideAType() {
        expect(
            """
            @Relationship(target: Tag.self) var tags: [Reference<Tag>]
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
