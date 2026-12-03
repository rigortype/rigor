# The slot sites table is an H-F0 oracle-rows harness with pinned disagreement counts, and the reader-count pin is not built

- **PR:** [#3631](https://github.com/rigortype/rigor/pull/3631)
- **Issue:** [#3571](https://github.com/rigortype/rigor/issues/3571)
- **Class:** open-choice
- **Precedent:** [#3586](https://github.com/rigortype/rigor/pull/3586)
- **Decided:** 2026-12-03

## Background

3487-G1's sites table lists every place in the engine that computes where positional values land, each with an
adapter that compares it with `Inference::SlotLanding`. The design record names four row kinds (*kernel*, *agrees*,
*drift*, *outside*) and says a site that disagrees without a drift row fails, as does a fixed site whose drift row
remains. It does not say where the table lives or how a row is pinned. H-F0 (#3554, landed in #3586) has since
given every CRuby-oracle harness three states and a registry of open issues.

## Options and trade-offs

- **Where the table lives.** (a) A Ruby constant in the spec with its own drift-row format: a second convention
  beside H-F0's, and the open-issue check rebuilt. (b) `spec/fixtures/oracle_rows/slot_landing_sites.yml`, loaded
  by `OracleRows.load_harness`: *agrees* and *kernel* are `sound`, *drift* is `stale(#N)`, and `registry.yml` gains
  #3532 and #3533. Taken. The sites are compared with the kernel and the kernel with CRuby, so the witness is one
  step removed; the oracle spec runs in the same suite.
- **What a row pins.** (a) The state alone: a partial fix of a stale site passes unnoticed. (b) The state, the
  number of shapes compared, and for a stale row the number that disagree. Taken: it costs K1 and B3 one edit each
  when they flip their rows, and makes an emptied adapter and a half-fixed site fail.
- **Sites without an adapter.** The record lists five more (`arguments_at_variable`, `GuardRebinding`, the
  `Narrowing` lookups, `CheckRules::ArgumentType`, the call side). H-F0 has no state for a row no spec proves, so
  they are recorded under a `not_driven` key with the record's reason, outside the rows.
- **What counts as disagreeing.** A slot that reads a value Ruby lands elsewhere. For the two block binders a slot
  left at `Dynamic[top]` that Ruby fills counts too, since #3533 reports both. For the type-variable zips and
  `ForYieldSlots.slots` a missing answer is counted apart as `unanswered` and is agreement: those sites give up
  precision by design.
- **The reader-count pin.** The record ends the section with a pinned count of `.requireds` and
  `required_positionals` readers. (a) Build it: every PR that adds a reader anywhere fails until it bumps the pin.
  (b) Leave it out: the issue's scope does not list it. Taken, and reported to the coordinator.

## Decision

The options marked "Taken". #3586 is a close precedent: it set the convention this table adopts, and its first
adopter pins extra per-row facts in the same file.

## To undo

Moving the table out of H-F0 changes `spec/support/slot_landing_sites.rb`'s `harness` and drops two lines from
`spec/fixtures/oracle_rows/registry.yml`. The reader-count pin can be added as its own spec at any time; nothing
depends on its absence. 3487-K1 and 3487-B3 depend on the row format when they flip their rows.
