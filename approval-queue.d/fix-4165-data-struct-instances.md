# `def.return-type-mismatch` does not count a `Data` or `Struct` instance that only a falsey edge of `&&` put in the value

- **PR:** [#4455](https://github.com/rigortype/rigor/pull/4455)
- **Issue:** [#4165](https://github.com/rigortype/rigor/issues/4165)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-31

## Background

A `Data` or `Struct` instance is never falsey, yet `x && y` over `x: K | nil` types as `K | nil | y`, and the return
rule reported the `K` on correct code (#4165). Reading the instance as never falsey in the types needs a proof that
`K.new` answers an instance. A project can redefine it (#2350), and each review round that tried to establish that
proof, from the source or from the method tables, found another way to redefine it.

## Options and trade-offs

- **(a)** Change the type, on a proof about `new`. Fixes every reader at once. Where the proof misses a redefinition,
  `flow.always-truthy-condition` is newly reported on correct code.
- **(b)** Keep the types and record the fact for the `&&` node, and let the return rule decline on it. No proof is needed and no
  report can be added. It fixes only the reader that asks, and only where the `&&` is the value the rule judges.
- **(c)** Leave #4165 open. No work, and the false report stays.

## Decision

(b), as for the other reports of this kind settled by keeping the type and withholding the report (#4253, #4338,
#4354). The cost is small: where a project's `K.new` answers `nil` and the declared return does not allow `nil`, a body
that ends on `K.new(v) && x` is no longer reported. The old report named `K`, which was not the value either. A second
loss: the rule judges only the last expression, so where the instance leaves earlier by an explicit `return`
(`return m if d` followed by `m && 1`, `m && (return m)`), master's report of the last expression was right by
accident and is gone.

The record is node-keyed, beside the statement-list doubts of #4145. A first version kept it among the scope's report
marks, where a `retry` carried it into its entry, typed the `begin` a second time and added a false
`call.undefined-method`.

## To undo

Remove `lib/rigor/inference/falsey_edge.rb` and its `require_relative` lines; its two `FalseyEdge.record` calls in
`StatementEvaluator#and_or_with_edges`; `Scope#record_falsey_edge` and `#falsey_edge_members`, with `sequence_doubt?`
back to a non-`nil` test; and `ReturnType.rests_on_falsey_edge?`, `unparenthesized` and the call to the first.
