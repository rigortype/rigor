# `Range#size` on a range not known to be of Integers reads `Dynamic[top]`, not the RBS union

- **PR:** [#4328](https://github.com/rigortype/rigor/pull/4328)
- **Issue:** [#4315](https://github.com/rigortype/rigor/issues/4315)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The engine typed `Range#size` as `non-negative-int` for every range, but Ruby answers `nil` for a `String` or `Date` range. The issue suggested answering what core RBS declares, `Integer | Float | nil`, for a range that is not of Integers. A first version of the change did that, and two correct programs then reported:

- `n = (a..b).size; n + 1` with `a` and `b` untyped, called with Integers, reported `call.possible-nil-receiver`.
- `n = (from..to).size; n ||= (from..to).to_a.size; n` with `String` ends, declared `-> Integer`, reported `def.return-type-mismatch` on a `Float` that a `String` range never answers.

## Options and trade-offs

- **The RBS union.** Keeps a check on an unguarded size of a `String` or `Date` range. It reports both programs above, because the element type often does not say which range it is.
- **`Dynamic[top]`.** Removes the wrong fold and adds no report on those programs. A `nil` from a `String` or `Date` range is then not reported, and a wrong method on such a size is not reported either.

## Decision

`Dynamic[top]`, with the cause `inferred_return_untyped`. False positives outrank the missed check: `master` answered an Integer for these ranges, so it did not report the `nil` either.

## To undo

In `lib/rigor/inference/method_dispatcher/shape_dispatch.rb`, replace the line `RangeSize.unknown_size(nominal, method_name) || Type::Combinator.non_negative_int` with `return nil if RangeSize.unknown_size(nominal, method_name)` followed by `Type::Combinator.non_negative_int`, so that the RBS tier answers. Then change the `Dynamic[top]` expectation in `shape_dispatch_spec.rb` to `be_nil`, change the `Dynamic[top]` assertion in `spec/rigor/analysis/range_size_nil_spec.rb` to `Float | Integer | nil`, delete that file's example "reports no nil and no Float on a size its range does not vouch for" (it pins this decision and fails after the revert), and update the sentence in `docs/type-specification/robustness-principle.md` and the changelog entry.
