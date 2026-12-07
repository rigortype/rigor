# The inlay-hint refresh's JSON-RPC `method:` key is pinned as a `HASH_KEY` row of the reflective-spelling ratchet

- **PR:** [#3728](https://github.com/rigortype/rigor/pull/3728)
- **Issue:** [#3493](https://github.com/rigortype/rigor/issues/3493)
- **Class:** gate-row
- **Precedent:** [ADR-132](../docs/adr/132-reflective-call-view.md)
- **Decided:** 2026-12-05

## Background

ADR-132 WD5's ratchet (`spec/rigor/source/reflective_spelling_ratchet_spec.rb`) pins every reflective spelling `lib/`
writes outside `Rigor::Source::ReflectiveCall`, one row per site. `InlayHintRefresh#request` sends
`workspace/inlayHint/refresh` with `@writer.write(id: ..., method: METHOD)`, and the scan counts that keyword argument
as one `reader` spelling. The PR's full CI run on `4c4155035` failed on the unpinned site.

## Options and trade-offs

- **A `HASH_KEY` row** (`[{ reader: 1 }, HASH_KEY]`): the spelling is the JSON-RPC message's `method` member, not a
  reflective read. Eleven `rigor/language_server/` rows already record the same key, among them #3697's two for
  `server.rb#handle_references` and `config_warning_announcer.rb#announce`, which writes the same message shape. A row
  of its own keeps a real reflective use in the file from hiding behind it.
- **Route it through `Rigor::Source::ReflectiveCall`**: the seam recognises calls that reach a method by name, and
  this is data, so it would answer nothing.
- **Spell the key differently**: the LSP names the member `method`.

## Decision

The `HASH_KEY` row, as #3697 did for the same key in the same directory. The precedent is ADR-132 WD5, which
names `:method` as a Hash key among the unrelated uses that are rows of their own with a reason. The fit is exact;
#3697's entries are still in the queue, so it is cited for the shape only.

## To undo

Delete the row in `spec/support/reflective_spelling_ratchet_rows.rb` along with the call it records.
