# A plain-RBS `@extrbs` type beside an `@rbs` / `#:` for the same slot is not read; the neighbour binds

- **PR:** [#3792](https://github.com/rigortype/rigor/pull/3792)
- **Issue:** [#1073](https://github.com/rigortype/rigor/issues/1073)
- **Class:** open-choice
- **Precedent:** [ADR-112](../docs/adr/112-extrbs-comment-channel.md)
- **Decided:** 2026-12-06

## Background

ADR-112 makes an `@extrbs` line equivalent to the `%a{rigor:v1:…}` annotation on the member. That fixes
what a refinement means, but a payload that is plain RBS (`@extrbs order: :asc | :desc`, valid under
WD1) has no annotation the refinement grammar reads, and the issue does not say what happens when an
`@rbs` / `#:` line states the same slot. Rigor cannot tell which of two plain types is right until
#1075's comparison exists.

## Options and trade-offs

1. Do not apply the plain `@extrbs` line by either route when a neighbour states the slot. The
   neighbour binds and the line is reported at `:info` (`source-rbs-annotation-not-honoured`), so it is
   not dropped silently (ADR-32 WD12).
2. Attach it as the annotation when the refinement grammar reads it, otherwise replace the neighbour's
   type for the slot. The first draft of this PR did this. Review found three wrong results: an
   annotation resolves class names from the top level (#3795), so a relative `Inner` named the wrong
   class; a type variable has no meaning as an annotation; and a type wider than the neighbour
   replaced it, widening the contract without anything reporting it.
3. Always attach it as the annotation. A payload like `:asc | :desc` does not parse in today's payload
   grammar, so the engine would report `dynamic.rbs-extended.unresolved` on valid input.

## Decision

Option 1. False positives and wrong types outrank honouring the line: the neighbour is the declaration
other tools read, and two plain types for one slot are a question for #1075's consistency check, not
for a silent pick.

A standalone plain payload, with no neighbour for its slot, is declared through RBS as the `@rbs` line
would be, when every lowercase alias and `_Interface` in it resolves at synthesis (RBS core, the file's
own declarations through the member's nesting, enclosing type parameters). Class names are not checked:
RBS resolves them in the declaring namespace, and a class another file declares is the common case.
Otherwise the payload is attached as the annotation only and the engine resolves it or reports
`dynamic.rbs-extended.unresolved`, unless it names a class by a relative name, which the annotation
would resolve from the top level (#3795): that line is reported and not applied.

## To undo

`apply_plain` and `apply_unknown` in
`plugins/rigor-rbs-inline/lib/rigor/plugin/rbs_inline/extrbs_comments/member_slots.rb`, and the
`classes:` gate in `extrbs_comments/name_scope.rb`. #1075 replaces the neighbour rule with the
consistency check; nothing else depends on it.
