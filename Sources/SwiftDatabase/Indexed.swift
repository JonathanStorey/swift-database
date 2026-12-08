/// A type whose values the database keeps in order by some of their properties, so a query filtering on them or sorting
/// by them reads only the values it returns, as SwiftData's `#Index` does.
///
/// ```swift
/// extension Note: Indexed {
///     static var indexes: [[PartialKeyPath<Note>]] { [[\.created], [\.isArchived, \.title]] }
/// }
/// ```
///
/// An index serves a query in one zone whose predicate compares its first properties with `==`, and may compare the
/// next with `<`, `>` or a range, each ANDed at the predicate's top, and whose sort is by the properties after those,
/// in order, all forward or all in reverse. So `[\.isArchived, \.title]` serves `#Predicate { !$0.isArchived }` sorted
/// by `title`, and a `@Records` list of it reads one batch rather than every note. A `Bool` read alone, or with `!`,
/// counts as `==`.
///
/// Text is kept in the order `SortDescriptor(\.title)` sorts it, Finder's on Apple platforms, so an index serves that
/// sort, but not `==` on the text, which compares as `String`'s `==` does. Elsewhere, such as on Linux, where that sort
/// runs in Swift, text is kept in `String`'s order, so an index serves `==` instead.
///
/// Indexes live in the database's file alone and never sync, so adding or removing one changes only how fast queries
/// run. As the database opens, it builds each new index, rebuilds one whose properties changed, and drops one no type
/// names any more. It also rebuilds every index holding text when the system or its language changes how text sorts.
public protocol Indexed {
    /// Each index, as the stored properties it orders values by, in order.
    static var indexes: [[PartialKeyPath<Self>]] { get }
}
