# A multi-overload `singleton(...)` parameter reports a union of class objects only when no guard can fix it

- **PR:** [#4238](https://github.com/rigortype/rigor/pull/4238)
- **Issue:** [#2851](https://github.com/rigortype/rigor/issues/2851)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

#2851 asks for a report when a union of class objects has one member that every overload refuses, and calls it free
of false positives. It is not: the engine does not narrow a union of class objects on `==`, `include?` or an early
exit ([#4239](https://github.com/rigortype/rigor/issues/4239)), so correct code that guards the union before the call
still shows the whole union at the call site, and the review of the PR ran such calls in Ruby 4.0 cleanly.

## Options and trade-offs

- The issue's rule as written. It restores the whole report, and adds false positives under guards on multi-overload
  parameters.
- Wait for #4239. No new false positive, and nothing lands.
- Report a union every member of which the overloads refuse. It still reports correct code: a member is an upper bound,
  so a `singleton(Numeric)` value can be `Integer`, and `q(m) if m <= Integer` runs.
- Report only a union whose members are each provably disjoint from every overload's class: both classes rather than
  modules, and neither an ancestor of the other. Single inheritance then rules out a value any overload accepts, so it needs no
  narrowing. `q(flag ? Integer : String)` stays unreported, as does any union with a module or a superclass in it.

## Decision

The fourth option. A missed report is cheaper than a report on a correct program, and #2851 stays open for the rest.
A one-overload parameter and a single class object are unchanged. The cost: an all-refused union is still reported in a
branch that never runs, `c = flag ? String : Symbol; q(c) if c == Integer`, until #4239 narrows it.

## To undo

In `class_object_overload_mismatch`, change `class_objects.all?` to `class_objects.any?` in the statement that holds
`params.all?` (the second one; changing the first, over `rbs_class_known?`, undoes nothing) and drop the
`disjoint_class_object?` condition. Flip the specs that pin the silence (in `argument_type_spec.rb` and the
`getresources` one in `non_nil_argument_mismatch_spec.rb`), update the paragraph in
`docs/type-specification/diagnostic-policy.md`, and reword `changelog.d/fixed/fix-2851-union-class-object-arg.md`.
