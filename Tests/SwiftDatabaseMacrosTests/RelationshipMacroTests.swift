import SwiftDatabaseMacros
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

/// What `@Relationship`, `@Reference` and `@References` write, and what they refuse.
struct RelationshipMacroTests {
    let macros: [String: MacroSpec] = [
        "Relationship": MacroSpec(type: RelationshipMacro.self),
        "Reference": MacroSpec(type: RelationshipMacro.self),
        "References": MacroSpec(type: RelationshipMacro.self),
    ]

    func expect(_ source: String, expands expanded: String, diagnostics: [DiagnosticSpec] = [], applying fixIts: [String]? = nil, fixed: String? = nil, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        assertMacroExpansion(source, expandedSource: expanded, diagnostics: diagnostics, macroSpecs: macros, applyFixIts: fixIts, fixedSource: fixed, indentationWidth: .spaces(4)) { failure in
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
                    static var isReference: Bool {
                        false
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
                        static var isReference: Bool {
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
                    static var isReference: Bool {
                        false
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

    @Test func aBareReference() {
        expect(
            """
            struct Album {
                @Reference var cover: Reference<Photo>?
            }
            """,
            expands: """
            struct Album {
                var cover: Reference<Photo>? {
                    get {
                        _cover.references.first
                    }
                }

                private var _cover = _RelationshipStorage<_Relationship_cover>()

                private enum _Relationship_cover: _RelationshipDescription {
                    typealias Holder = Album
                    typealias Target = Photo
                    static var name: String {
                        "cover"
                    }
                    static var isMany: Bool {
                        false
                    }
                    static var isReference: Bool {
                        true
                    }
                    static var deleteRule: Relationship.DeleteRule {
                        .nullify
                    }
                    static var source: String? {
                        nil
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
            ("@Relationship(target: Folder.self)", "@Relationship points at Tag, so its target: is Tag.self."),
            ("@References(to: Folder.self)", "@References points at Tag, so its to: is Tag.self."),
            ("@Relationship(target: Tag.self, deleteRule: rule)", "@Relationship's deleteRule is .nullify, .cascade or .deny."),
            ("@References(deleteRule: .cascade)", "@References cannot cascade, since others may hold the same values. Its deleteRule is .nullify or .deny."),
            ("@Relationship(source: \\Folder.notes)", "@Relationship's source is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@Relationship(source: \\Tag.notes.first)", "@Relationship's source is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@Relationship(inverse: \\Tag.notes)", "@Relationship takes no inverse:."),
            ("@Reference", "@Reference holds one value, as Reference<Tag>?. Use @References for many."),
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

    @Test func itOffersTheReferenceTypeForAPropertyWithoutIt() {
        // The attribute, the property as written, the message, the Fix-Its offered, and the property once the first is applied.
        for (attribute, property, message, fixIts, fixed) in [
            ("@Relationship", "var tags: [Tag.ID]", "@Relationship's property is [Reference<Tag>], not [Tag.ID].", ["Use [Reference<Tag>]"], "var tags: [Reference<Tag>]"),
            ("@Relationship(source: \\Folder.notes)", "var folder: Folder?", "@Relationship's property is Reference<Folder>?, not Folder?.", ["Use Reference<Folder>?"], "var folder: Reference<Folder>?"),
            ("@Relationship(target: Note.self)", "var notes", "@Relationship's property needs its type, [Reference<Note>] or Reference<Note>?.", ["Add the type [Reference<Note>]", "Add the type Reference<Note>?"], "var notes: [Reference<Note>]"),
            ("@Reference(to: Photo.self)", "var cover", "@Reference's property needs its type, Reference<Photo>?.", ["Add the type Reference<Photo>?"], "var cover: Reference<Photo>?"),
            ("@Reference", "var cover: Photo", "@Reference's property is Reference<Photo>?, not Photo.", ["Use Reference<Photo>?"], "var cover: Reference<Photo>?"),
            ("@References(to: Photo.self)", "var photos // in order", "@References's property needs its type, [Reference<Photo>].", ["Add the type [Reference<Photo>]"], "var photos: [Reference<Photo>] // in order"),
            ("@References", "var photos: [Photo.ID]?", "@References's property is [Reference<Photo>], not [Photo.ID]?.", ["Use [Reference<Photo>]"], "var photos: [Reference<Photo>]"),
            ("@Reference", "var cover", "@Reference's property needs its type, Reference<Target>?, where Target is the type it points at.", [], "var cover"),
        ] {
            expect(
                """
                struct Album {
                    \(attribute) \(property)
                }
                """,
                expands: """
                struct Album {
                    \(property)
                }
                """,
                diagnostics: [DiagnosticSpec(message: message, line: 2, column: 5, fixIts: fixIts.map { FixItSpec(message: $0) })],
                applying: Array(fixIts.prefix(1)),
                fixed: """
                struct Album {
                    \(attribute) \(fixed)
                }
                """
            )
        }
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
            diagnostics: [DiagnosticSpec(message: message, line: 2, column: 5)]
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
