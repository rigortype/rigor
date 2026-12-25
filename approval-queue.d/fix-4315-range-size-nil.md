# `Range#size` reads `Dynamic[top]` only where the element type is known to be no `Numeric`

- **PR:** [#4328](https://github.com/rigortype/rigor/pull/4328)
- **Issue:** [#4315](https://github.com/rigortype/rigor/issues/4315)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The engine typed `Range#size` as `non-negative-int` for every range, but Ruby answers `nil` for a `String` or `Date` range. The issue suggested answering what core RBS declares, `Integer | Float | nil`, for a range that is not of Integers. The engine often does not know a range's element type, so the question is which ranges stop reading an Integer.

## Options and trade-offs

- **RBS's union for every non-Integer element type.** Reports an unguarded size of a `String` range. It also reported `n = (a..b).size; n + 1` with `a` and `b` untyped and called with Integers.
- **`Dynamic[top]` for every non-Integer element type, an unknown one included.** Rejected after review: it brought new reports on correct programs. With `page` a `Range[untyped]`, `0.step(total - 1, page.size) { |x| row = x + 1; out << row if row.odd? }` reported `odd?` for `Numeric`, and `bar = "-" * (page.size + 1); first = bar[0]; first.upcase` reported a possible `nil`.
- **`Dynamic[top]` only where the element type has a member known to be no `Numeric`.** Removes the wrong fold for the ranges known not to count and changes nothing else. A nil test on a size of unknown element type still folds, as before.

## Decision

The third option. False positives outrank the remaining wrong fold, and every report the second option added came from a range of unknown element type.

## To undo

In `lib/rigor/inference/method_dispatcher/shape_dispatch.rb`, delete the two `RangeSize.uncounted_size` lines in `try_dispatch`, and the `require_relative "range_size"` line, and delete `range_size.rb` with its class comment, and delete its line under `discovered_superclasses` in `spec/rigor/declaration_facts/admission_census.yml`. The `Range` row of the size table stays as it is. In the specs, delete the example "reads Dynamic[top] where a member of the element type is known to be no Numeric" from `shape_dispatch_spec.rb`, and from `spec/rigor/analysis/range_size_nil_spec.rb` the examples "does not fold a nil test on the size of a range that does not count, and still reports a control" and "reads a project class that is no Numeric as one that does not count". Remove the `Range#size` sentence from `docs/type-specification/robustness-principle.md`, add `Range#size` back to the list before it, and drop the changelog entry.
