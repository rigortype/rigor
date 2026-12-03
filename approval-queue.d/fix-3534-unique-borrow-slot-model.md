# What counts as a slot of a call, and the floor a shared argument takes

- **PR:** [#3628](https://github.com/rigortype/rigor/pull/3628)
- **Issue:** [#3534](https://github.com/rigortype/rigor/issues/3534)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-03

## Background

#3534 asks that an argument keep its precise type in the callee only when no other slot of the same call can
reach the object, and gives two shapes: `twice(a, a)` and `with_block(a) { a << "s" }`. It does not say what a
slot is, how far "can reach" is followed, or what type the argument takes instead.

## Options and trade-offs

- **Slots.** The explicit receiver, each positional argument, each element of a literal splat, each keyword value,
  a splat or double splat's operand, a block-pass and a literal block with its parameter defaults (taken).
  Implicit `self`, explicit `self` and a constant receiver are not slots: what they hold is a holder read the call
  site cannot see, and counting them would floor every argument of every method call on `self`.
- **Reach.** The frame's existing alias facts, at the callee's entry (taken): the same local, a copy, a container
  holding it, a local a literal block's body reads, and, for a value that may hold anything (a call result, an
  index read, a lambda, an instance variable), any local the body has already handed on. A constant shares only
  with the same spelling in another slot, and a global reads as an instance variable does; reading a constant as a
  value that may hold anything would floor every literal-shaped local passed beside a class name once it is handed
  on. A new scan that follows elements or call results would catch `c = [a]; d = [a]; f(c, d)` and `twice(a,
  wrap(a))`, at the cost of a second alias analysis; those stay known limits.
- **The floor.** The alias floor's gradual callee floor (taken): a literal shape widens to its nominal with a
  gradual element, so the body reports nothing the other route could explain. Flooring only when the other slot
  provably writes would keep more precision and needs the other slot's writes, which a block-pass or a second
  parameter does not show at the call site. The floor is taken for every shared argument, including an accumulator
  a literal block only reads; the coordinator ruled that wider floor in. Measured on Rigor's own `lib` before
  review round 1 widened the reach: 560 call sites floored, no diagnostic added or removed.
- **Depth.** The floor is taken of what the argument holds as well, at every depth (review round 1): the callee
  floor of `[[1]]` keeps the element's shape, so `first_last([a], a)` still reported. A nominal whose type
  argument is a literal shape (`Hash[String, [1]]`) is floored through that argument; any other nominal is left as
  it is, as the callee floor leaves it elsewhere.
- **Left open, in [#3630](https://github.com/rigortype/rigor/issues/3630).** Two call results that answer one
  object, a constant that holds a local, one constant spelled two ways (`twice(LIST, Ns::LIST)`), a local that
  holds the object two containers deep (`c = [[a]]; deep(c, a)`), a container a block builds
  (`Array.new(2) { a }`) and an alias the callee's own parameter default makes still report on correct code. Comparing two values
  that may hold anything floors every pair of call-result arguments typed as literal shapes, which wants its own
  measurement.

## Decision

The slot list, the reach and the floor above, as `docs/type-specification/control-flow-analysis.md` § "An
argument another slot of the call can reach" now states them. No earlier decision covers which routes of a call
count as aliases, so this sets the precedent. It errs toward silence: a shared argument loses true positives in
the callee, and the shapes the reach does not follow keep the false positive the issue reported.

## To undo

Narrowing the slot list or the reach is a change to `AliasMutationFloor.shared_slots` and the spec section;
`spec/integration/unique_borrow_floor_spec.rb` has one example per slot kind and per route to flip.
