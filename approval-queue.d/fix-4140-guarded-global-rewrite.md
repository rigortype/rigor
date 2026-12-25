# A run-point row pinned `sound` becomes `withheld`, so that a guarded global stops folding past its writer

- **PR:** [#4278](https://github.com/rigortype/rigor/pull/4278)
- **Issue:** [#4140](https://github.com/rigortype/rigor/issues/4140)
- **Class:** gate-row
- **Precedent:** [#3884](https://github.com/rigortype/rigor/pull/3884)
- **Decided:** 2026-12-25

## Background

A guard on a global made the statement walk keep the restored binding past a call that writes the global, so `$g = 0; if !$g then end; bump; $g == 0` folded although `bump` had assigned `nil`. The fix joins that binding with `Dynamic[top]`. The run-point matrix row `gb-explicit-call`, pinned `sound` with `"s"?`, then dumps `"s" | Dynamic[top] | nil`, which the matrix computes as `withheld`.

## Options and trade-offs

- **Keep the skip.** The row stays `sound`, and the false positive of #4140 stays.
- **Join with the type the name reads with no flow fact.** The row would not move, but that type is the file's program-global seed, which leaves out compound writes, multiple assignment and writes in other files. The reported condition would still fold for those writers.
- **Join with `Dynamic[top]`.** Removes the false positive for every writer the search finds, and gives up the closed answer in this row. It also gives up reports Ruby agrees with, since the engine no longer says what the global cannot be: after `maybe` (`def maybe = ($g = nil if ENV["NEVER"])`), `$g = 0; if !$g then p 1 end; maybe; copy = $g; copy.length` no longer reports, although Ruby raises `NoMethodError`, and `$g == "s"` is no longer always falsey. The review's probe matrices counted 156 such reports lost against 147 false positives removed, and the corpora none ([#4284](https://github.com/rigortype/rigor/issues/4284)).

## Decision

Join with `Dynamic[top]` and re-pin the row as `withheld(guarded-global-writer-floor)`, a new rule in `spec/fixtures/oracle_rows/registry.yml`. #3884 added a withholding rule to `registry.yml` and re-pinned run-point rows to it to remove a false positive: the `stale(#3759)` rows, and also `cb-called-before-later-write`, which moved from `sound` to `withheld(later-write-capture)` as this row does. It had no queue entry of its own; its re-pins rested on ADR-138 WD3 item 2.

## To undo

Revert the PR: it restores the skip in `StatementEvaluator#forget_reached_globals`, the row's `sound` state and dump, removes the registry rule, and restores two asserts in `global_constant_guards/invalidation.rb`. Run before the PR was opened by restoring those files from the base: `run_point_matrix_spec`, `global_binding_after_call_spec` and `type_construction_spec` passed (628 examples).
