# `Range#size` keeps `non-negative-int`, and a mark only the condition reports read withholds them

- **PR:** [#4328](https://github.com/rigortype/rigor/pull/4328)
- **Issue:** [#4315](https://github.com/rigortype/rigor/issues/4315)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The engine typed `Range#size` as `non-negative-int` for every range, but Ruby answers `nil` for a `String` or `Date` range, so a nil test on the size was reported as always true. The engine often does not know a range's element type.

## Options and trade-offs

- **`Dynamic[top]` where the range may not count.** Rejected: it changes every calculation with the size. With `page` a `Range[untyped]` holding `1..3`, `bar = "-" * (page.size + 1); first = bar[0]; first.upcase` reported a possible `nil`.
- **`non-negative-int | nil`.** Rejected: the `nil` reaches every use. A `String` range whose size is read as `size.to_i + 1` was still reported.
- **The mark that `Hash#[]` takes, or `OptimisticOrigin::DERIVED`, for typing readers to see.** Rejected: each made some arm alive that no run reaches, or typed an `&&` / `||` operand that had been dropped, and reported on it.
- **A mark that only the condition reports read.** No type and no live arm changes.

## Decision

The fourth option. `size` over a range whose element type is not `Integer`, `Float`, `Rational`, `Complex` or `Numeric` itself takes `OptimisticOrigin::REPORT_ONLY`. `flow.always-truthy-condition` and `flow.unreachable-clause` decline where it reaches; every other reader computes what it did before. So a wrong reading of the element type only withholds a report or keeps one.

## To undo

In `lib/rigor/inference/method_dispatcher/shape_dispatch.rb`, delete the `RangeSize.mark_uncounted` line in `try_dispatch`, the blank line above it, and the `require_relative "range_size"` line, and delete `range_size.rb`. In `optimistic_origin.rb` delete `REPORT_ONLY`, `read`, `report_doubt?` and `report_mark`, and the clauses of `bound_mark` and `join_bound_marks` that name the cause. In `scope.rb` delete `read_mark`, put `optimistic_origin`, `optimistic_local` and `optimistic_ivar` back without `report:`, and do the same in `sig/rigor/scope.rbs` and in the `Scope` snapshot of `spec/rigor/public_api_drift_spec.rb`. In `certainty_gate.rb` delete this mark's clause from the `:report` branch and, if no other mark uses the mode, put `:any_doubt` back in the two collectors and in the comment on that mode, and delete the branch and its comment. In `statement_evaluator.rb` drop the `report_mark` call. In `certainty_gate_spec.rb` delete the `describe` that names #4315 and the `report_doubt?` and `report_mark` entries of the table of mark readers. Delete the `describe "Range#size"` examples that name a mark in `shape_dispatch_spec.rb`, and `range_size_nil_spec.rb`. Delete the sentence that begins "`Range#size` answers `nil`" in `robustness-principle.md`, the `Range#size` sentences and the `:report` wording in `inference-engine.md`, and the changelog entry.
