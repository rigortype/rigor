# The `"method"` key of `rigor definition`'s JSON document is recorded in the reflective-spelling ratchet as a Hash key

- **PR:** [#4187](https://github.com/rigortype/rigor/pull/4187)
- **Issue:** [#4178](https://github.com/rigortype/rigor/issues/4178)
- **Class:** gate-row
- **Precedent:** [#3619](https://github.com/rigortype/rigor/pull/3619)
- **Decided:** 2026-12-24

## Background

`CLI::DefinitionCommand#target_document` builds the `target` object of the `navigation/v0` document, whose keys include
`"method"` (the method name of a symbol target such as `Foo#bar`). The ADR-132 WD5 ratchet
(`spec/rigor/source/reflective_spelling_ratchet_spec.rb`) scans `lib/` for reflective spellings outside
`Rigor::Source::ReflectiveCall` and counts the string literal `"method"` as a handle reader, so the full CI failed with
`pinned nil, scanned {reader: 2}`. The literal is written twice: once in the default fields and once for a symbol.

## Options and trade-offs

- **Add a row with the gate's `HASH_KEY` reason.** The ratchet's header says a row with a reason "is not a reflective
  recognition: a Hash key named `method`", and gives it a row of its own so that it cannot hide a real use in the same
  file. One more allowlisted site.
- **Keep the scan from seeing the literal**, by deriving the key from a member name (`"method_name".delete_suffix`).
  A lane did this first, on the coordinator's instruction not to add a row. It moves no gate file, but it shapes the
  code around the gate, hides the key from the next reader, and leaves the ratchet with no record of the site.
- **Rename the JSON key** (`"method_name"`). It changes the document for the scan's sake, and `lens/v0` already uses
  `"method"` as a kind.

## Decision

Add the row, and revert the derivation. #3619 introduced the ratchet with 33 `HASH_KEY` rows of this kind, among them
the `to_h` of the CLI's protection reports, which write `"method"` as a key of a JSON document exactly as this does.
Same gate file, same reason.

## To undo

Delete the `rigor/cli/definition_command.rb#target_document` row from `spec/support/reflective_spelling_ratchet_rows.rb`
and rename the document's key in `DefinitionCommand#target_document`, `docs/internal-spec/navigation.md` and the
command's specs.
