# A pin of unknown type, or an all-capitals unresolved constant, in a pattern reads the match globals untyped

- **PR:** [#4322](https://github.com/rigortype/rigor/pull/4322)
- **Issue:** [#4149](https://github.com/rigortype/rigor/issues/4149)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-25

## Background

A value in an `in` or `=>` pattern is matched with `===`, which rebinds `$~` when the value is a Regexp. The issue left
open which values count and what the globals read afterwards.

## Options and trade-offs

- Floor every pin and every unresolved constant. It reports `possible nil receiver` on a value assigned under `if $1`
  after `case n in ^id` with `id = 3`, and after `in { body: Foreign::Body }`, both of which Ruby runs.
- Keep a pin whose type is proven not to be a Regexp, and an unresolved constant whose last segment has a lowercase
  letter. It rests on an inferred type, and on a naming convention, either of which can be wrong.
- Keep every pin of unknown type. It reports correct code on the no-match edge, which is the issue.

## Decision

The middle option. A pin is proven when every member of its type is `nil`, `true`, `false`, an Integer, a Float, a
Symbol or a String, value-pinned or nominal. Any other type floors, `Dynamic`, a refinement and an Integer range
included. An interpolated String or Symbol keeps the narrowing.

The cost remains on a pin of unknown type: `in ^re` with a parameter `re` reports `possible nil receiver` where a value
assigned under `if $1` is used, on a program Ruby runs. A CamelCase constant that names a Regexp in another file keeps
the earlier narrowing.

## To undo

To floor every pin again, in `lib/rigor/inference/match_rebinding/operands.rb`:

1. In `pattern_may_rebind?`, replace the `PinnedVariableNode` and `PinnedExpressionNode` arms with
   `when *PINNED_NODES then true`.
2. Delete `proven_not_regexp?`, its `private_class_method` line, `PINNED_VALUE_CLASSES` and
   `PINNED_VALUE_CLASS_NAMES`, and take the two constants out of `private_constant`.

Then in `spec/integration/fixtures/in_pattern_match_globals.rb`, change each `assert_type("nil", $1)` in `integer_pin`
and `kept_pins` to `assert_type("Dynamic[top]", $1)`, drop the `# STILL-DECIDED` marker in `integer_pin`, delete
`assigned_under_integer_pin` and `ternary_under_integer_pin` (both report once every pin floors), and regenerate the
snapshot with `UPDATE_SNAPSHOTS=in_pattern_match_globals`. Drop the list of proven types from the
"Regexp match-predicate narrowing" section of `docs/type-specification/control-flow-analysis.md`.
