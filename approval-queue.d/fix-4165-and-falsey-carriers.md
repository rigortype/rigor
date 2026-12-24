# A redefined `.new` on a `Data` or `Struct` class reads `Dynamic[top]`

- **PR:** [#4257](https://github.com/rigortype/rigor/pull/4257)
- **Issue:** [#4165](https://github.com/rigortype/rigor/issues/4165)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-25

## Background

#4165 stops a `Data` or `Struct` instance from surviving a falsey edge. The `.new` fold answers an instance even
when the project writes its own `self.new`, so `def self.new(v) = v && super` then reports an always-truthy
condition that the old code did not. Declining the fold does not help: the meta-introspection tier then answers the
class's instance type, as it does for any plain class ([#2350](https://github.com/rigortype/rigor/issues/2350)).

## Options and trade-offs

- **(a)** Decline and accept the new report as a known limit under #2350. No precision is given up, and correct
  code is reported.
- **(b)** Answer `Dynamic[top]` for `.new` when the project redefines it. The false report goes, and a redefined
  `.new` that does return the instance loses member precision until #2350 lets its `def` answer.

## Decision

(b). Nothing can be said about what a project's own `self.new` returns, so the fold fails open. `.[]` still
declines, because the ordinary dispatch reads its `def`.

## To undo

In `MemberShapeProjection#redefined_constructor_answer`
(`lib/rigor/inference/method_dispatcher/member_shape_projection.rb`), answer nil for `.new` too, and change the
`Dynamic[top]` expectations of the "a redefined constructor" examples in `data_folding_spec.rb` and
`struct_folding_spec.rb`. Nothing else depends on it.
