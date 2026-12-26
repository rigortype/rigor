# A number Range keeps reading an untyped value as `Numeric`, and `call.undefined-method` declines on it

- **PR:** [#4389](https://github.com/rigortype/rigor/pull/4389)
- **Issue:** [#4375](https://github.com/rigortype/rigor/issues/4375)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The issue asks that a number Range leave an untyped value untyped on its match edge. Built that way, the branch added reports that master did not make on programs Ruby runs: a `possible nil receiver` after `v = 2 if n`, and a call under a guard that cannot hold (`n.foo if n.is_a?(String)`). Master is silent there because it holds `Numeric`.

## Options and trade-offs

Leaving the value untyped removes the undefined-method reports, and also removes them on copies, instance variables and globals. It draws the new reports above.

Keeping `Numeric` and marking the local changes no type, so it can only remove reports. It covers the local the Range tested; a copy of it, an instance variable and a global read as before. A `top` value is treated as an untyped one.

## Decision

Keep `Numeric` and mark the local. A report that is new on correct code costs more than one that stays.

## To undo

Drop `Scope#with_range_narrowing_mark`, its two call sites in `Narrowing`, and the `range_numeric?` test in `call.undefined-method`.
