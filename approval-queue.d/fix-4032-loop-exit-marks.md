# A `while` / `until` loop keeps the optimistic-read mark of a lookup stored in its body, and seven loop shapes report that did not

- **PR:** [#4354](https://github.com/rigortype/rigor/pull/4354)
- **Issue:** [#4032](https://github.com/rigortype/rigor/issues/4032)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

A loop bound each name its body rebinds without the ADR-101 mark, so `v ? :hit : :miss` after the loop folded to `:hit` although the lookup can miss. Keeping the mark is what #4032 asks for. It also leaves the `nil` of a lookup visible to `call.possible-nil-receiver` when a later join meets it, so some correct programs report that were silent. Whether those reports are accepted is the maintainer's decision, to be taken before the PR is marked ready. They are not accepted by this entry's being written.

The shapes, each followed by `x = v ? v.succ : nil; x.succ` unless the shape reads `v` in the loop itself. `h` answers `Hash[Symbol, Integer]`, `s.flag` is true a few times, and each runs under Ruby without an error.

1. `v = s.h[:zzz] || 0` stored in the body.
2. `v = s.h[:a]; next unless v; v = v.succ` in the body.
3. `v = s.h[:zzz]`, then a loop whose body always runs and always stores `s.int`.
4. The same with `until done`.
5. A plain read, `v = s.h[:a]`, stored in the body. It is the most common shape and the direct effect of #4032.
6. A test of `v` at the top of the body, the lookup stored last, the loop ended by a flag.
7. An index walk: `while i < items.size`, a test of `v`, `i += 1; v = items[i]`.

A rough syntactic count over 916 survey files found 646 loops. Shape 1 is written in 9 of them, shapes 2 to 4 in none, a plain read in 197. The variable is tested for `nil` after the loop, in the same method, once, for a plain read.

## Options and trade-offs

- **Keep the mark across the loop's edges (taken).** `v ? :hit : :miss` after a loop no longer reads as proof. The shapes above report.
- **Leave the loop as it was.** No new report, and #4032 stays: a test after a loop folds against what Ruby does, and a `flow.` report can follow from the fold on correct code.

## Decision

The loop keeps the mark, by the rule in the control-flow specification's "Loop entry and exit edges": the fold that ADR-101 withholds outside a loop is withheld after one.

## To undo

Revert the PR's commits. That removes `lib/rigor/inference/loop_exit_marks.rb`, the calls to it in `statement_evaluator.rb` and `endless_loop_exit.rb`, the `carried:` argument of `BodyFixpoint.converge` with its `join_all` / `widen_into` split, the specs, the specification paragraph and the changelog fragment, and this entry.

Tested on a scratch clone of the branch: `git revert` of every commit since the merge base leaves the tree identical to master's, and `statement_evaluator_spec.rb`, `body_fixpoint_spec.rb`, `approval_queue_spec.rb` and `changelog_fragments_spec.rb` pass there (467 examples).
