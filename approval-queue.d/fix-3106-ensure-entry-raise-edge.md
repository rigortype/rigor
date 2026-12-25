# ADR-139 slice E3 lands in a patch release, and a narrowing a raise edge cannot place reads `Dynamic[top]` instead of being dropped

- **PR:** [#4350](https://github.com/rigortype/rigor/pull/4350)
- **Issue:** [#3106](https://github.com/rigortype/rigor/issues/3106)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

Issue #3106 is a false positive: a statement-level `ensure` clause was checked under the scope the `begin` leaves when it finishes, so `h[:k] ||= 0; begin; may_raise; h[:k] += 1; ensure; puts "zero" if h[:k] == 0; end` reported `flow.always-falsey-condition` on a branch Ruby takes whenever `may_raise` raises. Two things about the fix were nobody's decision yet.

The first is the vehicle. The fix is [ADR-139](../docs/adr/139-control-flow-edges-from-source-scopes.md)'s slice E3 (the clause enters from `Scope#at_raise_edge` over the scopes the body, each rescue clause and the `else` moved through), which the ADR plans as one slice of a sequence and does not schedule into a patch release.

The second is what a fact reads when the edge cannot place it. ADR-139's R2 says a fact that fails the identity test "is dropped", and its field table gives the fact class the fail-closed value "absent". Built that way, slice E3 reported on correct programs: with `h` declared `Hash[Symbol, String?]`, `h[:k] ||= "d"; begin; c.call; h[:k] ||= "e"; ensure; v = h[:k]; v.upcase; end` reported `call.possible-nil-receiver` on a slot that is never `nil`, because the dropped narrowing handed the read back to the declared `String?`. Five such programs stopped the lane (a slot the body writes at another key, or-writes again, adds to, first or-writes, and a reader chain the body tests again). The same programs with `rescue` in place of `ensure` already reported on `master`, where slice E2 dropped the fact the same way.

The ADR's text is unchanged by this pull request: it still says "dropped" and "absent". Ratifying this entry means amending R2 and the fact row of its field table.

## Options and trade-offs

- **Keep the drop and ship E3.** It follows the ADR as written and removes the issue's false positives, at the cost of new error-level reports on the correct programs above. A head-only report on a correct program is what this project weighs heaviest.
- **Floor at the `ensure` edge only.** No new report, but one rule would then read two ways: the same program reports under `rescue` and is silent under `ensure`.
- **Floor at every raise edge.** A slot narrowing, a method-chain fact or a guard's narrowing of a constant that some source does not hold identically stays on its key and reads `Dynamic[top]`; a fact every source holds is kept; a fact the starting scope does not hold is not created. It closes the `rescue` twins of the programs above as well. The cost is reports that were true: where the body really cleared the value (`h[:k] = nil` before the raise, an attribute writer storing `nil`) a rescue clause that dereferences it reported on `master` and is silent now, and `$g = "a"; begin; $g = nil; Integer("x"); ensure; $g.length; end`, which reported in the `ensure` clause, is silent too.
- **Wait for the ADR's own schedule.** The issue's false positives stay in the next patch release.

## Decision

Slice E3 lands now, and a failed fact floors at every raise edge. The trade is the one the project's false-positive discipline names: a withheld report on a program that raises costs less than a report on a program that runs. The coordinator of the batch ruled for the third option after the lane stopped on the five programs. The nearest earlier decision is [#4138](https://github.com/rigortype/rigor/pull/4138), which floors a slot narrowing a call may have made stale for the same reason and whose floor this one reuses; it is not ratified yet, so it is not cited as the precedent.

The three kinds with no type of their own (a `FactStore` fact, a `bot` guard's classes, a struct-fold mark) are still dropped: nothing reads the first, the second is read only for a receiver whose binding floors anyway, and the third only widens what folds.

## To undo

To return to the ADR's wording, replace the floor with a removal in `Scope#keep_raised_indexed`, `#keep_raised_chains` and `#keep_raised_constants` (`lib/rigor/scope/raise_edge.rb`) and delete `ClauseContentFloor.floor_facts`. Each was tried on this branch, one at a time: the examples under "a fact on a declared receiver" and "a guard's narrowing of a constant" in `spec/rigor/inference/statement_evaluator/ensure_edge_entry_spec.rb` then fail, as do the rows of `spec/rigor/inference/raise_sources_spec.rb` that now say "floors". The `slot_op` rows of the rescue edges in `spec/fixtures/oracle_rows/edge_matrix.yml`, the two chain assertions of `spec/integration/fixtures/rescue_arm_begin_writes.rb` and its precision snapshot would take their earlier pins back. `Inference::RetrySlotWidening.absorb` reads a floored slot of a `retry` scope as one that holds no narrowing; with the removal restored that test never matches and can go.

To take slice E3 back out, revert this pull request: the `ensure` clause then enters under the name list again (`#ensure_writes`, `#clause_writes`, `#widen_clause_entry`), the ten `ensure_raised` and `ensure_raised_before_write` rows of the edge matrix return to their earlier pins, and #3106 reopens. Nothing else reads the clause's entry yet; ADR-139's later slices (E4 onwards) are planned on top of E3.
