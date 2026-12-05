# flow.unreachable-clause skips the whole case of a subject whose nil-freeness is a bet

- **PR:** [#3744](https://github.com/rigortype/rigor/pull/3744)
- **Issue:** [#3753](https://github.com/rigortype/rigor/issues/3753)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-06

## Background

A value whose type omits `nil` on a bet, such as a second `shift` past an array's known length or a `Hash#[]`
answer read past `%a{implicitly-returns-nil}`, carries `Inference::OptimisticOrigin`'s mark. The always-truthy rule,
the `&&`/`||` gate and the branch elision (ADR-101) consult the mark; `flow.unreachable-clause` did not, so
`case x when Symbol … when NilClass … end` over such an `x` reported `when NilClass` on code CRuby runs through it.

## Options and trade-offs

- Judge each clause: skip only the clauses `nil` may match, and the `else` when no clause matches it. Keeps
  `when Float` over a `Symbol` answer reported, but every clause spelling needs its own nil reading (`when NilClass`,
  `when Object`, `when :a … else`, a lambda, a non-class test). Two review rounds of #3744 kept finding spellings it
  missed.
- Skip the whole `case` when its subject carries the mark, as the always-truthy rule folds no predicate over it.
  One line, no per-spelling reading; it loses every clause report over such a subject, including the dead `else`
  after `when Integer` and `when String` over `[1, "a"].sample`.

## Decision

The second, the escalated reviewer's conservative cut in #3744. A lost report costs precision only; the per-clause
reading kept costing false reports. The three `[1, "a"].sample` pins of `runner_check_rules_spec.rb` (and the three
silent pins beside them) now use `rand < 0.5 ? 1 : "a"`, a subject without the mark.

## To undo

Remove the `OptimisticOrigin.resolve` return in `UnreachableClauseCollector#collect_case`, the #3753 pin in
`runner_check_rules_spec.rb`, and the sentences in `inference-engine.md` (the fourth reader) and
`control-flow-analysis.md`. A per-clause reading would replace it rather than undo it.
