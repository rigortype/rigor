# I4 is pinned over the RBS tier's files, and I4(b) is kept as a per-function entry-set pin (Q10)

- **PR:** [#3576](https://github.com/rigortype/rigor/issues/3576) (Draft PR link added on push)
- **Issue:** [#3576](https://github.com/rigortype/rigor/issues/3576)
- **Class:** open-choice
- **Precedent:** [ADR-116](../docs/adr/116-hot-file-restructuring.md)
- **Decided:** 2026-12-04

## Background

ADR-116 WD14's I4 says (a) only `reach.rb` names a selection entry, plus `InterfaceShape.accepting` at its two pinned
sites, (b) each reach function names the entries its `RULES` column says, and (c) every `RULES` row names fixture
rows that match its kind. The design record leaves (b) to Q10 ("Hand-add a rule three ways on S1's head; keep or
drop"). Read literally over the engine, (a) would also catch `OverloadSelector`'s own files (selection lives there,
with `FacetDistribution` and `SplatArity` inside its loop) and `DeclaredConstructor`'s `select_declared` call, which
are not the tier.

## Options and trade-offs

- (a) over the whole engine: fails on the selector itself and on `DeclaredConstructor`, which the design keeps where
  they are. Over the tier's files (`rbs_dispatch.rb` and `rbs_dispatch/`): what WD14 is about, and P1 only has to
  point the `module Reach` lookup at `reach.rb`.
- (b) tied to `RULES` prose: the `return` / `probe` columns are sentences ("joins every gradual match"), so a check
  would need a second, machine-readable column per row. As an entry-set pin per function (the selection entries each
  reach function's call tree inside `Reach` names): of three ways to add a rule to one path, a new selector call
  (caught), a new branch over existing entries (not caught; the parity fixture's job), a changed argument such as
  `block_required` (not caught; the parity fixture's job), it catches the first, cheaply.
- Drop (b): the first way is then caught only if a fixture row happens to read it.

## Decision

(a) over the tier's files, and (b) kept as the per-function entry-set pin
(`spec/rigor/inference/method_dispatcher/rbs_dispatch_reach_spec.rb`); (c) is the existing
`dispatch_parity_spec.rb` check, which now reads the engine's `Reach::RULES`. The three-way reasoning above stands in
for Q10's hand experiment; the mutation table in the PR shows (b) failing when the probe's keyword branch is removed.

## To undo

Delete the I4(b) example and its `REACHED` table, or widen `TIER_FILES`; nothing else reads them.
