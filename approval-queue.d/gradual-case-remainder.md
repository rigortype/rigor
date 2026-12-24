# The nil of an unmatched `case` is withheld from the report by a mark, and an `elsif` chain over one variable counts as a `case`

- **PR:** [#4214](https://github.com/rigortype/rigor/pull/4214)
- **Issue:** [#4207](https://github.com/rigortype/rigor/issues/4207)
- **Class:** open-choice
- **Precedent:** [#3770](https://github.com/rigortype/rigor/pull/3770)
- **Decided:** 2026-12-24

## Background

A `case` without an `else` answers `nil` when no clause matches. Over an untyped value nothing can show that the clauses
cover every value, so correct code was reported as a possible nil receiver. The maintainer agreed that this `nil` should
not be reported for a `case`. The issue left two things open: how to keep it out of the report, and whether an `if` and
`elsif` chain that tests one variable against values or classes is the same construct.

## Options and trade-offs

- **Drop the `nil` from the type.** The first version did. It made new false positives: `x || 5` lost its `5`, and
  `x.nil?` folded to `false`.
- **Keep the `nil` in the type and mark the local**, so that only the report is withheld. Every other reader sees what
  it saw before. The mark does not follow the value through a method's return, a container or an instance variable, so
  those still report (#4215).
- **Leave `elsif` chains alone.** A chain and the `case` it spells out would then be read differently, and the element
  floor for #2426 turns such chains over a typed element into new reports on correct code.
- **Count such a chain as a `case`.** A real mistake in one, over an untyped variable, is no longer reported.

## Decision

The mark, on #3770's terms: that PR withheld the `nil` of `Array#pop` with the same `:popped_element` mark and left the
type unchanged. The `elsif` chain counts when every predicate tests the same variable and what is left past the last test
is untyped. A lone `if`, a chain that tests anything else and a written `nil` still report.

One existing example changed. "still fires when one arm is nameable and another is Dynamic" in
`spec/rigor/analysis/runner_spec.rb` got its `nil` from such a chain over an untyped parameter. It now writes
`else nil`, which keeps what it checks: a nameable arm beside an untyped one is reported.

## To undo

For the `elsif` chain only, delete `UnmatchedCase.mark_chain` and `UnmatchedCase.enter_elsif` with their calls in
`StatementEvaluator`, and the chain examples in `spec/rigor/inference/unmatched_case_spec.rb`. For all of it, revert the
PR.
