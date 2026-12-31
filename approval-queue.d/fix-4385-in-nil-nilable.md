# `in nil` removes `nil` on the unmatched edge only, and keeps the literal rule on an instance variable of literals

- **PR:** [#4456](https://github.com/rigortype/rigor/pull/4456)
- **Issue:** [#4385](https://github.com/rigortype/rigor/issues/4385)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-31

## Background

The issue asks that `in nil` take `nil` out of a subject as `when nil` does, leave `nil` on the matched edge, make no row the old engine did not, and follow [#4300](https://github.com/rigortype/rigor/pull/4300) for an instance variable. These do not all hold together. Narrowing the matched edge to `nil` as `when nil` does changes `possible nil receiver` to `undefined method ... for nil` inside the arm and adds rows for an instance variable there. #4300 narrows an instance variable only where a test holds, while `when nil` narrows its unmatched edge too.

## Options and trade-offs

- **Both edges as `when nil`.** One rule for `nil`, and a `dump_type` inside the arm reads `nil`. Rows inside `nil` arms change or appear.
- **The unmatched edge only.** Removes the false report the issue is about and changes nothing inside a `nil` arm. The arm reads the wider type.
- **For the instance variable,** narrowing every type as `when nil` would let a later test on a value a subclass writes be reported for a union of literals, which [#4383](https://github.com/rigortype/rigor/pull/4383) was built not to do.

## Decision

The unmatched edge only, for a subject the literal patterns do not already narrow. An instance variable narrows as under `when nil`, except one that holds a finite union of literals, whose unmatched edge keeps the #4383 rule. A `case … in` whose `else` or later clause is dead only because a `nil` pattern narrowed still gets no `flow.unreachable-clause` report, as for every literal pattern.

## To undo

`InPatterns.singleton_edges` returns the matched edge of the `when` reader in place of the entry scope to narrow both edges; drop its instance-variable line to narrow as `when nil` everywhere. The specification sentences and examples follow.
