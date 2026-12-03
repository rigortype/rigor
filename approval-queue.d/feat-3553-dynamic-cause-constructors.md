# Dynamic causes are named through two DynamicOrigin constructors, with one withheld cause and an experimental unattributed share

- **PR:** [#3623](https://github.com/rigortype/rigor/pull/3623)
- **Issue:** [#3553](https://github.com/rigortype/rigor/issues/3553)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-03

## Background

Issue #3553 (horizon slice H-C4) asks for constructors that take a cause, a `withheld` cause family, the
unattributed share of `Dynamic` in `rigor coverage`, and an allow-list of uncaused constructor lines. It was
labelled `ready-for-human` because no design fixes the constructor API or the cause names, and cause names
become public JSON vocabulary by v0.9. The v0.5.0 coordinator ruled that the lane designs them minimally and
records the choice here, with the new names documented as experimental so that ratification can still rename
them.

## Options and trade-offs

- **Where the constructor lives.** `Type::Combinator.untyped(cause:)` keeps the familiar spelling, but it would
  make the type layer take an inference-layer vocabulary it cannot record (it has no scope or node).
  `Inference::DynamicOrigin.untyped(cause, scope:, node:)` / `.dynamic(facet, cause, scope:, node:)` keep the
  vocabulary and the constructor in one module, and can record through `Scope#record_dynamic_origin` when the
  caller has a site. Taken: the second.
- **Whether the cause travels with the value.** Out of scope (horizon A3, v0.6). The constructors answer the
  same shared `Dynamic[top]` the combinator does, allocate nothing, and record only when given a site. The
  mutation floors work on types alone and have no site, so their cause is attributed at the construction line
  (and by the allow-list spec), not yet at a coverage site.
- **How many withheld causes.** One per floor module (five names) would name each rule, as v1.0's "every
  `withheld` row names its rule" wants; one name for all five keeps the public vocabulary small until a reader
  needs the split. Taken: one, `withheld_mutation_floor`, under a new tractability `withheld`.
- **Whether `analyzer_budget_cutoff` joins `withheld`.** The design note lists a budget cut as withheld, but
  moving it changes the existing `tractability_summary` output (`engine_gap` → `withheld`) on unchanged code.
  Left as `engine_gap`; ratification may move it.
- **The allow-list's key.** Per file, the count of distinct lines with an uncaused constructor
  (`spec/fixtures/uncaused_dynamic_constructors.yml`, 263 lines in 66 files at this PR). Keying on line text
  would catch a swap inside one file, but fails every lane that rewraps an untouched line in the 66 files
  involved. Per-file counts catch every net new line and force the list down when a line gains its cause.
- **The coverage fields.** `unattributed` and `unattributed_share` at the top of `--protection`'s JSON,
  `unattributed` on each `files` entry, and an `unattributed holes: N / M (P%)` text line, all documented as
  experimental in `docs/manual/15-type-protection-coverage.md`.

## Decision

The options marked "Taken" above. The precedent is the existing ADR-75 cause set and ADR-73 P6 tractability
axes, which this extends without renaming anything already shipped.

## To undo

Renaming `withheld_mutation_floor`, `withheld` or the coverage fields is a rename in
`lib/rigor/inference/dynamic_origin.rb`, `lib/rigor/cli/protection_report.rb` and the manual; nothing outside
this repository reads them yet. Splitting the cause per floor changes each floor module's `FLOOR` constant.
Reverting the constructors means converting the 30 floor lines back to `Type::Combinator.untyped` and raising
the five floor files' allow-list rows.
