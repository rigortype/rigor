# On rbs < 4.4, `Range#clamp` with a range argument answers `Range[Elem | T]`, typed arguments included

- **PR:** [#4289](https://github.com/rigortype/rigor/pull/4289)
- **Issue:** [#4199](https://github.com/rigortype/rigor/issues/4199)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The rbs < 4.4 core overlay declared `(Range[Elem?]) -> Range[Elem]` for `Range#clamp`'s range form. That arm accepts a `Range[untyped]` argument gradually, so `r.clamp(ru).begin.nan?` on a `Range[Integer]` reported `call.undefined-method` for `Integer`, although CRuby 4.1 puts the argument's bound into the result. Removing the false positive with a signature change also widens the answer for a typed argument, so the fix gives up precision.

## Options and trade-offs

- Declare `[T] (Range[T?]) -> Range[Elem | T]` first and drop both older one-argument arms, as rbs 4.4.0 declares the range form. It is a data-only change. Cost: `r.clamp(2..5)` on a `Range[Integer]` reads `Range[Dynamic[top] | Integer]` instead of `Range[Integer]`, so an undefined method called on an element of that result is no longer reported.
- Keep `Range[Integer]` for a typed range argument by changing how overload selection treats a `Range[untyped]` argument (see #3790). It keeps the precision, but it is an engine change that reaches every overloaded method, not only this one.

## Decision

The first option. A false positive on correct code outranks the element type of one method that only Ruby 4.1 has, and the rbs 4.4 side already reads the same answer, which [#4194](https://github.com/rigortype/rigor/pull/4194) records as a known limit. The two-argument arms stay non-generic. One answer also moves for an untyped argument: `r.clamp(u)` was `Dynamic[Range[Dynamic[top]] | Range[Integer]]` and is now `Range[Dynamic[top] | Integer]`, so a method `Range` does not have is now reported on it.

## To undo

Restore the four-arm declaration in `data/core_overlay/range_clamp.rbs`, the third `assert_type` in `spec/integration/fixtures/ruby41_core_methods/demo.rb` and the three-row `clamp_losses` in `spec/integration/ruby41_core_methods_spec.rb`, and delete the #4199 examples there and `spec/integration/range_clamp_rbs_inline_spec.rb`. Doing that brings the #4199 report back. Nothing else depends on the new answer.
