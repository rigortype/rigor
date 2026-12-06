# A plain-RBS `@extrbs` type beside an `@rbs` / `#:` for the same slot is the type used

- **PR:** [#3792](https://github.com/rigortype/rigor/pull/3792)
- **Issue:** [#1073](https://github.com/rigortype/rigor/issues/1073)
- **Class:** open-choice
- **Precedent:** [ADR-112](../docs/adr/112-extrbs-comment-channel.md)
- **Decided:** 2026-12-06

## Background

ADR-112 makes an `@extrbs` line equivalent to the `%a{rigor:v1:…}` annotation on the member. That fixes
what a refinement means, but a payload that is plain RBS (`@extrbs order: :asc | :desc`, valid under
WD1) has no annotation the refinement grammar reads, and the issue does not say what happens when an
`@rbs` / `#:` line states the same slot. Rigor cannot tell which of two plain types is "more precise"
until #1075's comparison exists.

## Options and trade-offs

1. Ignore the plain `@extrbs` line when a neighbour states the slot. The neighbour binds, but the
   author's line is dropped, which ADR-32 WD12 forbids doing silently, and a notice would contradict
   WD1's "plain RBS draws no diagnostic".
2. Always attach it as the annotation. A payload like `:asc | :desc` does not parse in today's payload
   grammar, so the engine would report `dynamic.rbs-extended.unresolved` on valid input.
3. Attach it as the annotation when the refinement grammar reads it (`String`, `Array[String]`),
   otherwise replace the neighbour's type for that slot (an `@rbs name:` / `return:` line, or the slot
   inside a `#:` method type). The `@extrbs` type wins in both, as the issue asks.

## Decision

Option 3. The annotation route keeps the neighbour as the declaration and lets the existing exceeds
check report a proven-disjoint pair as `rbs.contradicting-signature`; the replace route is the only
way to honour a type the payload grammar cannot carry yet. A plain pair the two routes cannot place
(a trailing `def x = … #: T` assertion, an `@rbs` method type with `|` overloads) is reported, not
applied.

## To undo

`apply_plain` in `plugins/rigor-rbs-inline/lib/rigor/plugin/rbs_inline/extrbs_comments/member_slots.rb`.
#1075 replaces the rule with the consistency check; nothing else depends on it.
