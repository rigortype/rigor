# A failed `===`, `eql?` or `equal?` against a literal leaves an instance variable's type as it was

- **PR:** [#4300](https://github.com/rigortype/rigor/pull/4300)
- **Issue:** [#4231](https://github.com/rigortype/rigor/issues/4231)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The issue asks these three tests to narrow a union of literals on a local and on an instance variable, and does not say which edges. An instance variable's type is the union of the writes in its own class, which a subclass or `instance_variable_set` can extend. Removing a member on the failed edge made a second test fold, so `return "S" if @mode.eql?("slow")` after the same test for `"fast"` reported an always-truthy condition that Ruby evaluates false. `case`/`when` already narrows both edges of an instance variable for a Symbol, Integer, `nil` or boolean literal, and shows the same report there.

## Options and trade-offs

- Both edges: the same as `when`, and the most precise for a class nothing else writes. It adds the false report to three more spellings, and to String instance variables, which `when` does not narrow.
- The edge where the test holds only: a match proves the value whoever wrote it, so the guarded branch reads the literal and the issue's lookup is quiet. The other edge keeps the whole union, so a later test is not folded and an exhaustive chain keeps its `else`.
- No instance variables: nothing new can be reported there, and the issue's acceptance row for an instance variable read is not met.

## Decision

The holding edge only. It meets the issue and removes a member only where the test itself proves the value. Where no member equals the literal, as in `@mode.equal?(:turbo)` over `:fast | :slow`, the test says nothing about the variable, for the same reason: a subclass may have written it. A `bot` there joined as nothing once the value was copied out, and reading the literal instead added its class to the variable after the branches joined. Locals keep both edges and their `bot`, since every write to a local is in view. `when` is not changed.

## To undo

For both edges, delete the `:ivar` branch of `analyse_literal_test` (`lib/rigor/inference/narrowing.rb`), which keeps the falsey type and declines an unmatched literal, together with its `miss_target` parameter, and the instance-variable paragraph of "Literal tests other than `==`" in `docs/type-specification/control-flow-analysis.md`. The examples of `spec/rigor/inference/literal_test_narrowing_spec.rb` that read an instance variable's failed edge, the six silent programs about it and the group on a literal the class never writes would be rewritten or removed with it. For no instance variables, drop `ivar` from `LOCAL_AND_IVAR`. Nothing else depends on the choice.
