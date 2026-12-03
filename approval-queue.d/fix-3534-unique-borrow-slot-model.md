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

- **Slots.** The explicit receiver, each positional argument, each element of a literal splat, each keyword
  value, a splat or double splat's operand, a block-pass and a literal block (taken). Implicit `self`, explicit
  `self` and a constant receiver are not slots: what they hold is a holder read the call site cannot see, and
  counting them would floor every argument of every method call on `self`.
- **Reach.** The frame's existing alias facts, at the callee's entry (taken): the same local, a copy, a container
  holding it, a local a literal block's body reads, and, for a value that may hold anything (a call result, an
  index read, a lambda, an instance variable), any local the body has already handed on. A new scan that follows
  elements or call results would catch `c = [a]; d = [a]; f(c, d)` and `twice(a, wrap(a))`, at the cost of a
  second alias analysis; those stay known limits.
- **The floor.** The alias floor's gradual callee floor (taken): a literal shape widens to its nominal with a
  gradual element, so the body reports nothing the other route could explain. Flooring only when the other slot
  provably writes would keep more precision and needs the other slot's writes, which a block-pass or a second
  parameter does not show at the call site. The floor is taken for every shared argument, including an
  accumulator a literal block only reads; the coordinator ruled that wider floor in. Measured on Rigor's own
  `lib`: 560 call sites floored, no diagnostic added or removed.
- **A nominal argument** is left as it is, as the callee floor leaves it elsewhere.

## Decision

The slot list, the reach and the floor above, as `docs/type-specification/control-flow-analysis.md` § "An
argument another slot of the call can reach" now states them. No earlier decision covers which routes of a call
count as aliases, so this sets the precedent. It errs toward silence: a shared argument loses true positives in
the callee, and the shapes the reach does not follow keep the false positive the issue reported.

## To undo

Narrowing the slot list or the reach is a change to `AliasMutationFloor.shared_slots` and the spec section;
`spec/integration/unique_borrow_floor_spec.rb` has one example per slot kind and per route to flip.
