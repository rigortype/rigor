# In operand position only a call written as a write drops a method-chain fact

- **PR:** [#3848](https://github.com/rigortype/rigor/pull/3848)
- **Issue:** [#3799](https://github.com/rigortype/rigor/issues/3799)
- **Class:** open-choice
- **Precedent:** [#3838](https://github.com/rigortype/rigor/pull/3838)
- **Decided:** 2026-12-09

## Background

A statement-position call on a narrowed root drops the root's method-chain facts unless it is a
proven read (#3838). Issue #3799 asked for the same drop where an attribute write is another
expression's operand (`puts(o.r = 4)`), which the evaluator typed as a pure value. The issue names
attribute writes; it does not say what a call that is not a write should do in that position
(`f(o.reset)`, `f(o.value)`). The first version of the change dropped the fact for every call there
that is not a proven read, as the statement form does.

That version reported one false positive on Rigor's own source,
`lib/rigor/sig_gen/observation_collector.rb`: after `pair.key.is_a?(Prism::SymbolNode)`,
`safe_type_of(scope, pair.value)` dropped the fact and `pair.key.unescaped` was reported as an
undefined method on `Prism::Node`. `pair.value` is a reader no proof covers, as most readers are.

## Options and trade-offs

- **Every unproven call drops, as in a statement.** One rule for both positions, and
  `f(o.reset); o.r.upcase` is no longer typed from a stale fact. It reports the shape above, which
  people write: a guard on one reader, another reader of the same root passed as an argument, the
  guarded reader again. The five survey targets measured showed no new row, but Rigor's own tree
  did.
- **Only a call written as a write drops.** An attribute or index write, a compound attribute
  write, an attribute or index target, and a `send` / `public_send` / `__send__` of a literal
  writer name, Symbol or String. Every other call in operand position keeps the answer it had before the change. The
  two positions disagree: `o.reset` as a statement drops the fact and `f(o.reset)` does not, so a
  mutator passed as an argument leaves a stale fact (pinned as a known limit in the spec).

## Decision

Only a call written as a write drops, on the coordinator's ruling during the v0.5.0 stabilisation
batch. A false positive on correct code outranks agreement with the statement form (ADR-5), and
the kept answers are the ones the engine already gave, so the change moves only the shapes the
issue names. The precedent fits in direction: #3838 kept a fact across a call on positive proof
that it is a read; this keeps it in operand position unless the call is written as a write. The
`&&` / `||` right-operand rule of the same PR counts write syntax only, for the same reason.

## To undo

Count every call on a narrowed root that `ChainReadStability.stable_read?` does not prove, by
asking `IndexedNarrowing.invalidate_chain_after_call` in `OperandChainEffects.drop?` (the first
version of PR #3848 did). The `mutator` and `unproven_read` examples of
`spec/rigor/inference/operand_chain_effects_spec.rb` and the paragraph in
`docs/internal-spec/inference-engine.md` pin the current reading, and
`lib/rigor/sig_gen/observation_collector.rb` would need its key bound to a local again.
