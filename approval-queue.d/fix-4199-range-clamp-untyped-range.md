# On rbs < 4.4, `Range#clamp` with a range argument answers `Range[untyped]`, typed arguments included

- **PR:** [#4289](https://github.com/rigortype/rigor/pull/4289)
- **Issue:** [#4199](https://github.com/rigortype/rigor/issues/4199)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The rbs < 4.4 core overlay declared `(Range[Elem?]) -> Range[Elem]` for `Range#clamp`'s range form. That arm accepts a `Range[untyped]` argument gradually, so `r.clamp(ru).begin.nan?` on a `Range[Integer]` reported `call.undefined-method` for `Integer`, although CRuby 4.1 puts the argument's bound into the result. Removing the false positive with a signature change also widens the answer for a typed argument, so the fix gives up precision, and it leaves the overlay different from rbs 4.4.0.

## Options and trade-offs

- `(Range[untyped]) -> Range[untyped]`, followed by `(untyped) -> untyped`, as the one-argument arms. A data-only change. Cost: a `clamp` with a typed range argument on rbs < 4.4 reads `Range[Dynamic[top]]`, so its element type is gone and an undefined method called on an element is no longer reported. It differs from rbs 4.4.0, which reads `Range[Dynamic[top] | Integer]` on a `Range[Integer]`.
- `[T] (Range[T?]) -> Range[Elem | T]`, as rbs 4.4.0 declares it. It keeps the receiver's element type in the union, and it also keeps the receiver's `nil`: `(1..hi)` with `hi: Integer?` is a `Range[Integer?]`, so `(1..hi).clamp(u).each { |v| v + 1 }` reported `call.possible-nil-receiver` on correct code that was silent before.
- Keep `Range[Integer]` for a typed range argument by changing how overload selection treats a `Range[untyped]` argument (see #3790). It keeps the precision, but it is an engine change that reaches every overloaded method, not only this one.

## Decision

The first option. The last arm is for an argument not known to be a `Range` (untyped, or typed as an interface): it matches both one-argument arms, and because it answers `untyped` rather than `Range[untyped]` the result stays `Dynamic`, as before. Without it, `ri.clamp(u).min` was reported where an `Integer` is expected although the program runs. A false positive on correct code outranks the element type of one method that only Ruby 4.1 has, and matching upstream's text would have added one. The two two-argument arms stay as they were. rbs 4.4.0's own declaration still reports the nilable-receiver shape; the root is that a range's iteration hands `nil` to the block ([#4299](https://github.com/rigortype/rigor/issues/4299)). The answer for an untyped `u` stays `Dynamic`: it was `Dynamic[Range[Dynamic[top]] | Range[Integer]]` and is `Dynamic[Dynamic[top] | Range[Dynamic[top]]]`, so no method on it is reported. Not reported, before or after: `ri.clamp(5)` and `ri.clamp("x")`, which raise `TypeError`. No longer reported: a method `Range` lacks, on the result of a `clamp` whose argument may not be a `Range` (`Range[Integer]?`, `Range[Integer] | String`) or is not one (`5`).

## To undo

1. Restore `data/core_overlay/range_clamp.rbs`, its header comment included, to its content before this PR: the arms `(Elem? min, Elem? max) -> Range[Elem]`, `(Range[Elem?] range) -> Range[Elem]`, `(untyped min, untyped max) -> Range[untyped]` and `(Range[untyped] range) -> Range[untyped]`, in that order.
2. In `spec/integration/fixtures/ruby41_core_methods/demo.rb`, make the `range.clamp(3..7)` assertion `Range[Integer]`.
3. In `spec/integration/snapshots/ruby41_core_methods.yml`, make `assertions.13` `Range[Integer]`.
4. In `spec/integration/ruby41_core_methods_spec.rb`, delete the `Range#clamp with a range argument (#4199)` group, make `clamp_losses` three equal rows again (`expected "Range[Integer]", got "Range[Dynamic[top] | Integer]"`), and restore the comment above it, which says the overlay keeps `Range[Integer]` and that the three assertions are the only rows on 4.4.
5. Delete `spec/integration/range_clamp_rbs_inline_spec.rb`.

Doing that brings the #4199 report back. Nothing else depends on the new answer.
