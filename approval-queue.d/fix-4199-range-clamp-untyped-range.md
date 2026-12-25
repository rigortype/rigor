# On rbs < 4.4, `Range#clamp` with a range argument answers `Range[untyped]`, typed arguments included

- **PR:** [#4289](https://github.com/rigortype/rigor/pull/4289)
- **Issue:** [#4199](https://github.com/rigortype/rigor/issues/4199)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The rbs < 4.4 core overlay declared `(Range[Elem?]) -> Range[Elem]` for `Range#clamp`'s range form. That arm accepts a `Range[untyped]` argument gradually, so `r.clamp(ru).begin.nan?` on a `Range[Integer]` reported `call.undefined-method` for `Integer`, although CRuby 4.1 puts the argument's bound into the result. Removing the false positive with a signature change also widens the answer for a typed argument, so the fix gives up precision, and it leaves the overlay different from rbs 4.4.0.

## Options and trade-offs

- `(Range[untyped]) -> Range[untyped]` as the only one-argument arm. A data-only change. Cost: a one-argument `clamp` on rbs < 4.4 reads `Range[Dynamic[top]]`, so its element type is gone and an undefined method called on an element is no longer reported. It differs from rbs 4.4.0, which reads `Range[Dynamic[top] | Integer]` on a `Range[Integer]`.
- `[T] (Range[T?]) -> Range[Elem | T]`, as rbs 4.4.0 declares it. It keeps the receiver's element type in the union, and it also keeps the receiver's `nil`: `(1..hi)` with `hi: Integer?` is a `Range[Integer?]`, so `(1..hi).clamp(u).each { |v| v + 1 }` reported `call.possible-nil-receiver` on correct code that was silent before.
- Keep `Range[Integer]` for a typed range argument by changing how overload selection treats a `Range[untyped]` argument (see #3790). It keeps the precision, but it is an engine change that reaches every overloaded method, not only this one.

## Decision

The first option. A false positive on correct code outranks the element type of one method that only Ruby 4.1 has, and matching upstream's text would have added one. The two two-argument arms stay as they were. rbs 4.4.0's own declaration still reports the nilable-receiver shape; the root is that a range's iteration hands `nil` to the block ([#4299](https://github.com/rigortype/rigor/issues/4299)). One answer also moves for an untyped argument: `r.clamp(u)` was `Dynamic[Range[Dynamic[top]] | Range[Integer]]` and is now `Range[Dynamic[top]]`, so a method `Range` does not have is now reported on it.

## To undo

1. Restore the four arms in `data/core_overlay/range_clamp.rbs`, in this order: `(Elem? min, Elem? max) -> Range[Elem]`, `(Range[Elem?] range) -> Range[Elem]`, `(untyped min, untyped max) -> Range[untyped]`, `(Range[untyped] range) -> Range[untyped]`.
2. In `spec/integration/fixtures/ruby41_core_methods/demo.rb`, make the `range.clamp(3..7)` assertion `Range[Integer]`.
3. In `spec/integration/snapshots/ruby41_core_methods.yml`, make `assertions.13` `Range[Integer]`.
4. In `spec/integration/ruby41_core_methods_spec.rb`, make `clamp_losses` three equal rows again (`expected "Range[Integer]", got "Range[Dynamic[top] | Integer]"`), and delete the `Range#clamp with a range argument (#4199)` group.
5. Delete `spec/integration/range_clamp_rbs_inline_spec.rb`.

Doing that brings the #4199 report back. Nothing else depends on the new answer.
