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

The fourth option. `size` over a range whose element type is not known to be a `Numeric` takes `OptimisticOrigin::REPORT_ONLY`. `flow.always-truthy-condition` and `flow.unreachable-clause` decline where it reaches; every other reader computes what it did before. So a wrong reading of the element type only withholds a report or keeps one.

## To undo

In `lib/rigor/inference/method_dispatcher/shape_dispatch.rb`, delete the `RangeSize.mark_uncounted` line in `try_dispatch`, the blank line above it, and the `require_relative "range_size"` line. Delete `range_size.rb` and its line under `discovered_superclasses` in `spec/rigor/declaration_facts/admission_census.yml`. In `optimistic_origin.rb` delete `REPORT_ONLY`, `read`, `report_doubt?` and `report_mark`, and the two clauses of `bound_mark` and `join_bound_marks` that name the cause. In `scope.rb` and `sig/rigor/scope.rbs` take the `report:` keyword off the three mark readers. In `certainty_gate.rb` delete the `:report` mode and put `:any_doubt` back in the two collectors. In `statement_evaluator.rb` drop the `report_mark` call. Delete the specs that name #4315 in `certainty_gate_spec.rb`, `shape_dispatch_spec.rb` and `range_size_nil_spec.rb`, the sentence that begins "`Range#size` answers `nil`" in `robustness-principle.md`, the `Range#size` sentences and the `:report` wording in `inference-engine.md`, and the changelog entry.
