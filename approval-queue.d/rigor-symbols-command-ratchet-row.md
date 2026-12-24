# The `:method` row kind of `rigor symbols` is recorded in the reflective-spelling ratchet

- **PR:** [#4216](https://github.com/rigortype/rigor/pull/4216)
- **Issue:** [#4180](https://github.com/rigortype/rigor/issues/4180)
- **Class:** gate-row
- **Precedent:** [#3619](https://github.com/rigortype/rigor/pull/3619)
- **Decided:** 2026-12-24

## Background

`Reflection::DefinitionSites::METHOD_ROW` is the `:method` tag of a declaration row. The ADR-132 WD5 ratchet counts the Symbol as a reflective reader, so `spec/rigor/source/reflective_spelling_ratchet_spec.rb` failed with an unpinned row.

## Options and trade-offs

- **One constant and one row with a reason.** The literal is written once and the ratchet records it.
- **A row per use.** Five rows for the same tag.
- **Deriving the literal** so the scan does not see it, which hides the site.

## Decision

One constant and one row, with the new reason `SYMBOL_ROW_KIND`. #3619 introduced the ratchet with rows of this kind for tags and keys that are not recognitions.

## To undo

Delete the row and the reason from `spec/support/reflective_spelling_ratchet_rows.rb` and rename the row kind in `definition_sites/declaration_rows.rb`, `navigation/symbols.rb` and `cli/symbols_command.rb`.
