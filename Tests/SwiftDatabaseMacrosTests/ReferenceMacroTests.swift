import SwiftDatabaseMacros
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

/// What `@Reference` and `@References` write, and what they refuse.
struct ReferenceMacroTests {
    let macros: [String: MacroSpec] = [
        "Reference": MacroSpec(type: ReferenceMacro.self),
        "References": MacroSpec(type: ReferenceMacro.self),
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
                @References(to: Note.self, deleteRule: .cascade) var notes: References<Note>
            }
            """,
            expands: """
            struct Folder {
                var notes: References<Note> {
                    get {
                        _notes.references(of: self)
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
                    @Reference(from: \\Folder.notes) public var folder: Reference<Folder>
                }
            }
            """,
            expands: """
            extension Library {
                final class Note {
                    public var folder: Reference<Folder> {
                        get {
                            _folder.reference(of: self)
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
                @References(from: \\Contact.self) var friends: References<Contact>
            }
            """,
            expands: """
            struct Contact {
                var friends: References<Contact> {
                    get {
                        _friends.references(of: self)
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

    @Test func aBareReference() {
        expect(
            """
            struct Album {
                @Reference var cover: Reference<Photo>
            }
            """,
            expands: """
            struct Album {
                var cover: Reference<Photo> {
                    get {
                        _cover.reference(of: self)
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
                var tags: References<Tag> {
                    get {
                        _tags.references(of: self)
                    }
                }
            }
            """
        for (attribute, message) in [
            ("@References(to: Folder.self)", "@References points at Tag, so its to: is Tag.self."),
            ("@References(to: Tag.self, deleteRule: rule)", "@References's deleteRule is .nullify, .cascade or .deleteOrphans."),
            ("@References(from: \\Folder.notes)", "@References's from: is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@References(from: \\Tag.notes.first)", "@References's from: is a key path to a property of Tag, such as \\Tag.items, or \\Tag.self for its own other side."),
            ("@References(inverse: \\Tag.notes)", "@References takes no inverse:."),
            ("@Reference", "@Reference holds one value, as Reference<Tag>. Use @References for many."),
        ] {
            expect(
                """
                struct Note {
                    \(attribute) var tags: References<Tag>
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
            ("@References", "var tags: [Tag.ID]", "@References's property is References<Tag>, not [Tag.ID].", ["Use References<Tag>"], "var tags: References<Tag>"),
            ("@References", "var tags: [Reference<Tag>]", "@References's property is References<Tag>, not [Reference<Tag>].", ["Use References<Tag>"], "var tags: References<Tag>"),
            ("@Reference(from: \\Folder.notes)", "var folder: Folder?", "@Reference's property is Reference<Folder>, not Folder?.", ["Use Reference<Folder>"], "var folder: Reference<Folder>"),
            ("@References(from: \\Folder.notes)", "var notes", "@References's property needs its type, References<Folder>.", ["Add the type References<Folder>"], "var notes: References<Folder>"),
            ("@Reference(to: Photo.self)", "var cover", "@Reference's property needs its type, Reference<Photo>.", ["Add the type Reference<Photo>"], "var cover: Reference<Photo>"),
            ("@Reference", "var cover: Photo", "@Reference's property is Reference<Photo>, not Photo.", ["Use Reference<Photo>"], "var cover: Reference<Photo>"),
            ("@Reference", "var cover: Reference<Photo>?", "@Reference's property is Reference<Photo>, not Reference<Photo>?.", ["Use Reference<Photo>"], "var cover: Reference<Photo>"),
            ("@References(to: Photo.self)", "var photos // in order", "@References's property needs its type, References<Photo>.", ["Add the type References<Photo>"], "var photos: References<Photo> // in order"),
            ("@References", "var photos: [Photo.ID]?", "@References's property is References<Photo>, not [Photo.ID]?.", ["Use References<Photo>"], "var photos: References<Photo>"),
            ("@Reference", "var cover", "@Reference's property needs its type, Reference<Target>, where Target is the type it points at.", [], "var cover"),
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
        let message = "@References's property has no initial value or accessors: the database fills it."
        expect(
            """
            struct Note {
                @References var tags: References<Tag> = []
            }
            """,
            expands: """
            struct Note {
                var tags: References<Tag> = []
            }
            """,
            diagnostics: [DiagnosticSpec(message: message, line: 2, column: 5)]
        )
    }

    @Test func itRefusesAPropertyOutsideAType() {
        expect(
            """
            @References(to: Tag.self) var tags: References<Tag>
            """,
            expands: """
            var tags: References<Tag> {
                get {
                    _tags.references(of: self)
                }
            }
            """,
            diagnostics: [DiagnosticSpec(message: "@References must be on a property of a struct, class or actor.", line: 1, column: 1)]
        )
    }
}
