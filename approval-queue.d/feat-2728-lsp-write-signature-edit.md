# The write-signature edit is offered only on a saved buffer and outside `effects:`, keeps the sig file's line endings, and writes only the class shells its method needs

- **PR:** [#3495](https://github.com/rigortype/rigor/pull/3495)
- **Issue:** [#2728](https://github.com/rigortype/rigor/issues/2728)
- **Class:** open-choice
- **Precedent:** [#3494](https://github.com/rigortype/rigor/pull/3494)
- **Decided:** 2026-12-01

## Background

The coordinator settled that the action's line is exactly what `rigor sig-gen` writes for the method, merged by
sig-gen's own writer restricted to that one method, previewed, and offered only on the published buffer version.
Four questions were left: what to do when the buffer differs from the file sig-gen reads, what to do when sig-gen's
output depends on a whole-project run, how the inserted text meets a CRLF `sig/` file, and what "restricted to the one
method" means for the class shells the writer adds beside every method of a file.

## Options and trade-offs

- **Unsaved buffer.** `rigor sig-gen` reads the file on disk. Feeding the generator the buffer means a second input
  path through the generator and the discovery tables, and a line no CLI run reproduces. Offering only when the
  buffer equals the file costs the action until a save.
- **`effects:` opt-in.** sig-gen then adds `%a{pure}` and envelope annotations from a whole-project `rigor check`.
  Running it per request is the project-wide cost the brief rules out; writing the line without the annotation would
  differ from sig-gen's. Declining costs the action in those projects.
- **CRLF.** The writer inserts `\n` lines whatever the file uses, so `sig-gen --write` leaves a CRLF file mixed. The
  edit can carry the writer's bytes, or the same lines with the file's line ending. VS Code normalises an inserted
  `\n` to the document's ending either way; other clients do not.
- **Class shells.** Every candidate of a file carries all the file's shells (a `Struct.new` layout's empty class, a
  core subclass, a withheld base). Writing them all beside one method declares classes the user did not ask about,
  and an empty declaration reads less precisely than none: with `class Point < ::Struct[untyped]` and no members
  written, `Point.new(1, 2).sum` types as `untyped` and `Point#sum` turns `equivalent` (Enumerable declares `sum`).
  Keeping none would leave a header whose superclass, or a line whose type, names a class no signature declares.

## Decision

Offer only when the buffer's bytes equal the file on disk; decline in a project with `effects:`; insert with the
target file's line ending (`\r\n` when its first line ends so); keep a shell only when it is the method's class, an
ancestor of it on the run's superclass chain, or a class the method's line names (a rooted spelling, `::Outer::Pair`,
must be its full name; a bare or partly qualified one, `Pair` or `Outer::Pair`, its trailing segments; review round 1
caught the first version dropping a qualified spelling). The buffer-equals-disk rule was accepted in review round 1.
The precedent is #3494's: withhold an action that might be wrong rather than offer a weaker one.

## To undo

The four rules live in `Rigor::LanguageServer::SignatureAction`: `#on_disk?`, the `effects_enabled?` check in
`#provide`, the `crlf?` branch in `#update_changes`, and `#with_own_shells`. Each has an example in
`spec/rigor/language_server/signature_action_spec.rb` and a sentence in `docs/internal-spec/language-server.md`
§ "Writing the inferred signature".
