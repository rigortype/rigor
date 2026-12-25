# A pin of unknown type, or an all-capitals unresolved constant, in a pattern reads the match globals untyped

- **PR:** [#4322](https://github.com/rigortype/rigor/pull/4322)
- **Issue:** [#4149](https://github.com/rigortype/rigor/issues/4149)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-26

## Background

A value in an `in` or `=>` pattern is matched with `===`, which rebinds `$~` when the value is a Regexp. The issue left
open which values count and what the globals read afterwards.

## Options and trade-offs

- Floor every pin and every unresolved constant. It reports `possible nil receiver` on a value assigned under `if $1`
  after `case n in ^id` with `id = 3`, and after `in { body: Foreign::Body }`, both of which Ruby runs.
- Keep a pin whose type is proven to run no match, and an unresolved constant whose last segment has a lowercase
  letter. It rests on an inferred type, and on a naming convention, either of which can be wrong.
- Keep every pin of unknown type. It reports correct code on the no-match edge, which is the issue.

## Decision

The middle option. A pin is proven when every member of its type is `nil`, `true`, `false`, an Integer (a range of them
included), a Float, a Symbol, a String, an Array, a Hash, a Range, a class object, or a refinement of one of those.
`Proc` and `Method` are not, since a lambda in the same method shares its `$~`. A pinned expression that may run a
match floors whatever its type. An interpolated String or Symbol keeps the narrowing.

One kind of added report is left, and the maintainer accepted it as a known limit on 2026-12-26: a value the floor
leaves unknown keeps both arms of a test, so a value assigned under `if $1` may be `nil`. Its triggers are a pin of
unknown type, an unresolved all-capitals constant (in a structure or bare), and a `case` whose `when` test reassigns
the subject. Ruby runs this program, which `master` passes silently:

```ruby
return unless line =~ /^(\w+)=(\d+)$/
pad = nil
case line
in ^re
  pad = 2 if $1
  puts pad + 1    # possible nil receiver
end
```

The same program written with `when re`, or with `if line =~ re`, reports on `master`. A CamelCase constant that names a
Regexp in another file keeps the earlier narrowing.

## To undo

To floor every pin again, in `lib/rigor/inference/match_rebinding/operands.rb`:

1. In `pattern_may_rebind?`, replace the `PinnedVariableNode` and `PinnedExpressionNode` arms with
   `when *PINNED_NODES then true`.
2. Delete `pinned_expression_may_rebind?`, `proven_not_regexp?`, their `private_class_method` lines,
   `PINNED_VALUE_CLASSES` and `PINNED_VALUE_CLASS_NAMES`, and take the two constants out of `private_constant`.

Then in `spec/integration/fixtures/in_pattern_match_globals.rb`, delete `integer_pin`, `kept_pins`, `kept_containers`,
`assigned_under_integer_pin` and `ternary_under_integer_pin` (each pins a pin that keeps the narrowing), and regenerate
the snapshot with `UPDATE_SNAPSHOTS=in_pattern_match_globals`. Drop the list of proven types from the "Regexp
match-predicate narrowing" section of `docs/type-specification/control-flow-analysis.md`.
