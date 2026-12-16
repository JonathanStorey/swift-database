# How changes merge

Two people can change the same value at once: one on a phone and one on a laptop, or one in an editor while a sync
brings in someone else's edit. The database never makes you pick a whole value. It merges property by property and
keeps every change that does not collide, so a title edited here and a checklist item ticked there both survive.

This guide covers when merges happen, what each kind of property does by default, and how to give a type its own rules
with `Mergeable`.

## Every merge is a three-way merge

A merge looks at three versions of the value:

- **The base**, the version both changes started from.
- **Ours**, one changed version.
- **Theirs**, the other changed version.

Comparing each side with the base shows what each side changed. A property only one side changed takes that change. A
property both sides changed the same way takes it once. Only a property both sides changed **differently** is a
conflict, and the database settles each conflict on its own, so it never costs the rest of the value.

```swift
// Base:         Note(title: "Groceries", isPinned: false, tags: ["home"])
// This device:  Note(title: "Groceries for Sunday", isPinned: false, tags: ["home"])
// Other device: Note(title: "Groceries", isPinned: true, tags: ["home", "weekend"])
// Merged:       Note(title: "Groceries for Sunday", isPinned: true, tags: ["home", "weekend"])
```

## Server merges and draft merges

Merges happen in two separate places, with different sides and different rules for a conflict.

| | A server merge | A draft merge |
|---|---|---|
| When | The server sends a value that also has changes not yet sent. | A context saves a draft, or a value changes in the database while a context holds a draft of it. |
| Base | The last version the server confirmed. | The version the draft opened from. |
| Ours | The value saved on this device, with its unsent changes. | The draft, with the user's unsaved edits. |
| Theirs | The server's version. | The value saved in the database now. |
| A conflict keeps | The side modified later, or this device's change when a date is missing. | The draft. |
| A deletion | Wins over an edit from either side. | Loses to the draft: saving the draft brings the value back. |

A change can go through both. While the user types, a sync saves another device's edit. The open draft takes the
edit at once, keeping the user's own changes on top. When the user saves, the draft merges onto what is saved. When the
device syncs, the saved value merges with whatever the server holds by then.

### Server merges

The database keeps the base for every value, the last version the server confirmed. When the server sends a newer
version while local changes are still waiting to go up, that version becomes the new base, and the local changes merge
on top. Whatever still differs from the server's version goes up in the same sync, since a sync fetches, then sends.

Each value carries `modified`, when it was last saved. The database sets it whenever the app saves a change, and a
server that stores it beside the value hands it back with every fetch. A conflict keeps the side modified later:

- **Both dates known:** the later edit wins, wherever and whenever it synced. An edit made offline last week loses to
  one made this morning, even if last week's syncs last.
- **A date missing on either side**, or the two equal: this device's unsent change wins, and the device that syncs last
  wins. A server that cannot store the date can give its own modification time instead, so the change that reached the
  server later wins.

```swift
// Base:                   Note(title: "Groceries")
// Phone, offline, 9:00:   Note(title: "Groceries for Sunday")
// Laptop, synced, 9:30:   Note(title: "Weekend groceries")
// Phone syncs at 10:00:   Note(title: "Weekend groceries"), and the phone has nothing left to send.
```

`modified` belongs to the whole value, not to each key. A device that edits a note's title at 10:00 and its body at
10:05 saves a value modified at 10:05, so its title beats another device's title made at 10:03. The later save of
the value wins a conflicting key, not the later edit of that key. Keys only one side changed never conflict.

A value deleted on either side stays deleted, even if the other side edited it. Your own upload coming back from the
server is recognized and ends the pending change without merging, so a counter never counts its own increment twice.

### Draft merges

A context keeps the version each draft opened from as its base. Two things merge into a draft:

- **A save elsewhere**, such as a sync or another context, while the draft is open. An untouched draft simply shows the
  new value. An edited draft keeps the user's edits on top of it.
- **Saving the draft itself.** `save()` merges the draft onto whatever is saved now.

Where both changed one property, the draft wins: the user is looking at it and chose it. If another device deletes a
value the user is editing, the draft is kept, and saving it brings the value back as new.

## What each kind of property does

When both sides changed a property, its shape decides how far the merge can look inside it. A merge goes as deep as the
shape allows, and only what still collides is a conflict, settled by the later edit or by the draft.

| Property | Both sides changed it | Example |
|---|---|---|
| A nested struct | Merges property by property, at every depth. | `address.city` here and `address.zip` there: both kept. |
| `String`, `Int`, `Double`, `Bool`, `Date`, `UUID`, `URL`, `Data` | One value: a conflict unless both made the same change. | `title` set to "A" here and "B" there: a conflict. |
| An optional | Merges what it wraps when both sides hold a value. Set here and `nil` there is a conflict. | `dueDate` moved here and cleared there: a conflict. |
| A raw-value enum | One value. | `priority` set to `.high` here and `.low` there: a conflict. |
| An enum with associated values | The same case on both sides merges its payload key by key. Different cases are a conflict. | `.circle(radius:)` on both: the radii merge. `.circle` here and `.square` there: a conflict. |
| `Set` | By membership: what either side added is added, and what either side removed is removed. | `"work"` added here, `"home"` removed there: both happen. |
| `Dictionary` | Key by key, each value by its own type. | `scores["ann"]` here and `scores["bo"]` there: both kept. |
| An array of `Identifiable` elements | Element by element, matched by `id`, each element merged property by property. | Item 2's text edited here, item 3 ticked there: both kept. Item 2 added here, item 5 deleted there: both happen. |
| Any other array | Like lines in a text merge: insertions and removals from both sides are kept, in place. An element both sides replaced differently makes the whole array a conflict. | `"eggs"` appended here, `"milk"` removed there: both happen. |
| `ClosedRange`, `Range`, `CGPoint` and other positional arrays | Position by position. | `origin.x` moved here and `origin.y` there: both kept. |
| `@References` and `@Reference` | Each reference merges on its own, so additions from both sides are all kept. | A tag added here and another there: the note has both. |
| `@Asset` | By file: a `Mergeable` asset type merges the contents, and two different files otherwise conflict. | Two edits to one drawing: the drawing's own merge, or a conflict. |

A few things to keep in mind when designing a type:

- **Use a struct, not a `String`, for structured text.** A `String` is one value, so two edits to one note body
  conflict, and one side wins. `.byWord()` below merges edits to different words.
- **Give list elements an `id`.** An array of `Identifiable` elements merges edits inside each element. A plain array
  only merges insertions and removals, and any element both sides replaced conflicts as a whole array.
- **Use a `Set` for membership.** Tags, flags and selections merge additions and removals from both sides.

### Versions that cannot read each other

Devices update at different times, so a merge can meet JSON from another version of the app. A merge never throws:

- **A key this version cannot read**, such as another version's change of type or an enum case this version does not
  know, keeps the server's value. An app never uploads its own shape over another version's data.
- **A key this version does not declare**, such as a newer version's property, is kept through every save, so an older
  version never removes a newer version's data.

## Merge a type your own way with Mergeable

A type that knows better than "one side wins" conforms to `Mergeable`. The database uses its merge wherever the type
appears, at any depth: as a property, inside an array or dictionary, or as an enum's payload.

```swift
/// How often the note was opened, which adds the opens from every device.
struct Opens: RawRepresentable, Codable, Mergeable {
    var rawValue: Int
    func merging(with theirs: Opens, from base: Opens) throws(MergeConflict) -> Opens {
        try merging(with: theirs, from: base, using: .rawValue(.sum()))
    }
}

struct Note: Codable, Identifiable {
    var id: UUID = UUID()
    var opens: Opens = Opens(rawValue: 0)
}

// Base: 4 opens. This device opened it twice (6), another device three times (7). Merged: 9.
```

Versioning, which `SwiftDatabase` re-exports, has strategies for common cases:

| Strategy | Merges |
|---|---|
| `.sum()` | Numbers, adding each side's change, such as counters. |
| `.maximum()` | Comparable values, keeping the greater, such as a last-opened date. |
| `.trueWins()` | A `Bool` that either side can set, such as "read". |
| `.byMembership()` | Sets and option sets, keeping what either side added and dropping what either side removed. |
| `.byWord()` | Text, word by word, so edits to different words combine. |
| `.byElement()` | Arrays and text, element by element, like lines. |
| `.byID()` | Arrays of `Identifiable` elements, element by element. |
| `.byKey()` | Dictionaries, value by value. |

`.rawValue(_:)` applies any of them to a `RawRepresentable` wrapper, so the model keeps a meaningful type, such as
`Opens`, rather than a bare `Int`.

### What to consider when writing a merge

- **It only runs when both sides changed the value.** If only one side changed it, that change is kept without calling
  your merge.
- **Give the same answer whichever side is ours.** Each device merges with itself as ours, so a merge that favors one
  side, such as "keep ours on a tie", can leave two devices with different results until the next sync. `.sum()`,
  `.maximum()` and `.byMembership()` are symmetric.
- **Throw `MergeConflict` when you cannot decide.** The conflict then goes to the later edit, or to the draft in a
  draft merge, as for any other property.
- **The base can be missing.** A value created on two devices at once has no common version. Without a base, only
  equal values merge unless the strategy can merge without one, as `.maximum()` and `.trueWins()` can.
- **Keep it a pure function of its three inputs.** The database calls it on its own queue during a sync or a save, and
  decodes only the value that conflicts, so a merge stays fast even in a large value.
- **A whole struct can conform.** A `Codable` type that conforms to `Mergeable` without writing `merging` merges
  property by property, as it would anyway. Write `merging` to replace that with your own rule, such as keeping a
  start and end date together.

## Where to go next

- [Modeling data](Models.md) covers the shapes a stored type can hold.
- [Working with a context](Context.md) covers drafts, saving, and following changes from elsewhere.
- [Building a server](Servers.md) covers `merge(snapshot:)`, storing `modified`, and how a server applies what it
  fetches.
