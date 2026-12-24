# A multi-overload `singleton(...)` parameter reports a union of class objects only when every member is refused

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
- Report only a union every member of which is refused. No guard that keeps a member can make such a call correct, so
  it needs no narrowing. `q(flag ? Integer : String)` stays unreported.

## Decision

The third option. A missed report is cheaper than a report on a correct program, and #2851 stays open for the other
half. A one-overload parameter is unchanged and still reports a union with one refused member.

## To undo

Change `class_objects.all?` back to `class_objects.any?` in `class_object_overload_mismatch`, flip the two specs that
pin the silence (the one-accepted-member rows in `argument_type_spec.rb` and the `getresources` one in
`non_nil_argument_mismatch_spec.rb`), and update the paragraph in `docs/type-specification/diagnostic-policy.md`.
