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

    @Test func aToManyWithAnInverseAndARule() {
        expect(
            """
            struct Note {
                @Relationship(deleteRule: .cascade, inverse: \\Tag.notes) var tags: [Reference<Tag>]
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
                    typealias Target = Tag
                    static var name: String {
                        "tags"
                    }
                    static var isMany: Bool {
                        true
                    }
                    static var inverse: String? {
                        "notes"
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .cascade
                    }
                    static func _checkInverse() {
                        _relationshipInverse(\\Tag.notes, of: Note.self)
                    }
                }
            }
            """
        )
    }

    @Test func aToOnePointerWithTheDefaultRule() {
        expect(
            """
            extension Library {
                struct Note {
                    @Relationship public var folder: Reference<Folder>?
                }
            }
            """,
            expands: """
            extension Library {
                struct Note {
                    public var folder: Reference<Folder>? {
                        get {
                            _folder.references.first
                        }
                    }

                    private var _folder = _RelationshipStorage<_Relationship_folder>()

                    private enum _Relationship_folder: _RelationshipDescription {
                        typealias Target = Folder
                        static var name: String {
                            "folder"
                        }
                        static var isMany: Bool {
                            false
                        }
                        static var inverse: String? {
                            nil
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

    @Test func aSymmetricRelationshipIsItsOwnInverse() {
        expect(
            """
            extension Library {
                final class Person {
                    @Relationship(isSymmetric: true) var friends: [Reference<Person>]
                }
            }
            """,
            expands: """
            extension Library {
                final class Person {
                    var friends: [Reference<Person>] {
                        get {
                            _friends.references
                        }
                    }

                    private var _friends = _RelationshipStorage<_Relationship_friends>()

                    private enum _Relationship_friends: _RelationshipDescription {
                        typealias Target = Person
                        static var name: String {
                            "friends"
                        }
                        static var isMany: Bool {
                            true
                        }
                        static var inverse: String? {
                            "friends"
                        }
                        static var deleteRule: Relationship.DeleteRule {
                            .nullify
                        }
                        static func _checkInverse() {
                            _relationshipInverse(\\Person.friends, of: Person.self)
                        }
                    }
                }
            }
            """
        )
    }

    @Test func notSymmetricIsAPointer() {
        expect(
            """
            struct Person {
                @Relationship(isSymmetric: false) var spouse: Reference<Person>?
            }
            """,
            expands: """
            struct Person {
                var spouse: Reference<Person>? {
                    get {
                        _spouse.references.first
                    }
                }

                private var _spouse = _RelationshipStorage<_Relationship_spouse>()

                private enum _Relationship_spouse: _RelationshipDescription {
                    typealias Target = Person
                    static var name: String {
                        "spouse"
                    }
                    static var isMany: Bool {
                        false
                    }
                    static var inverse: String? {
                        nil
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .nullify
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

    @Test func itRefusesAnInverseWithoutItsType() {
        expect(
            """
            struct Note {
                @Relationship(inverse: \\.notes) var tags: [Reference<Tag>]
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
            diagnostics: [DiagnosticSpec(message: "@Relationship's inverse must name a type and one of its properties, such as \\Tag.notes.", line: 2, column: 5)]
        )
    }

    @Test func itRefusesASymmetryThatIsNotALiteral() {
        expect(
            """
            struct Person {
                @Relationship(isSymmetric: flag) var friends: [Reference<Person>]
            }
            """,
            expands: """
            struct Person {
                var friends: [Reference<Person>] {
                    get {
                        _friends.references
                    }
                }
            }
            """,
            diagnostics: [DiagnosticSpec(message: "@Relationship's isSymmetric must be true or false.", line: 2, column: 5)]
        )
    }
}
