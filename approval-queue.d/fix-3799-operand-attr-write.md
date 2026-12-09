# In operand position an attribute write drops only the written attribute's method-chain fact

- **PR:** [#3848](https://github.com/rigortype/rigor/pull/3848)
- **Issue:** [#3799](https://github.com/rigortype/rigor/issues/3799)
- **Class:** open-choice
- **Precedent:** [#3838](https://github.com/rigortype/rigor/pull/3838)
- **Decided:** 2026-12-09

## Background

A statement-position call on a narrowed root drops every method-chain fact of the root unless it
is a proven read (#3838). Issue #3799 asked for a drop where an attribute write is another
expression's operand (`puts(o.r = 4)`), which the evaluator typed as a pure value, so `o.r` kept a
stale fact. The issue does not say how much such a write should drop, nor what a call that is not a
write should do in that position (`f(o.reset)`, `f(o.value)`).

Two wider versions of the change were built and measured before this one:

- Dropping every fact of the root for every call there that is not a proven read reported Rigor's
  own `lib/rigor/sig_gen/observation_collector.rb`: after `pair.key.is_a?(Prism::SymbolNode)`,
  `safe_type_of(scope, pair.value)` dropped the fact and `pair.key.unescaped` was reported.
- Dropping every fact of the root for a write only still reported correct code that master leaves
  alone: after `return unless o.key.is_a?(Integer)`, `f(o.seen = true)` made `o.key.bit_length`
  an undefined method on `Numeric` (the review of PR #3848).

## Options and trade-offs

- **Every unproven call drops every fact of the root, as in a statement.** One rule for both
  positions. It reports both shapes above.
- **A write drops every fact of the root.** Agrees with the statement form for writes. It reports
  the second shape: a guard on one attribute, a write of another as an argument, the guarded one
  again.
- **A write drops the fact of the attribute it writes, and nothing else.** The issue's own case is
  fixed, and no fact about another attribute moves, so the answers that change are the ones that
  were stale. The two positions disagree: `o.seen = true` as a statement drops `o.key`'s fact and
  `f(o.seen = true)` does not, and a mutator passed as an argument (`f(o.reset)`) leaves every
  fact in place.
- **Re-narrow the written attribute to the written value's type** when the accessor pair is proven
  plain. It would keep `f(o.key = 7); o.key.bit_length` silent. Nothing proves an `attr_accessor`
  today: the discovery tables record it as a name with no body, as #3838 found for readers, so
  this needs a proof that does not exist yet.

## Decision

A write drops the fact of the attribute it writes, and nothing else, on the coordinator's rulings
during the v0.5.0 stabilisation batch: a false positive on correct code outranks agreement with
the statement form (ADR-5), and the PR must not report where master was silent. A write is an
attribute write, a compound attribute write, an attribute target, or a `send` / `public_send` /
`__send__` of a literal writer name, Symbol or String. The precedent fits in direction: #3838 kept
a fact across a call on positive proof that it is a read; this ends a fact in operand position only
on the syntactic evidence that its own attribute was written. The re-narrowing is left out for want
of the proof. In its place, on a further ruling, a fact that admits every value the write may store
is kept as it was (`f(o.key = 7)` on an `Integer` fact keeps `Integer`): the write cannot
contradict it, keeping it is master's answer and adds no narrowing, so it needs no proof that the
accessor is plain. An untyped value, or a union with an untyped member, is admitted, as an untyped value is at any
other boundary, on a third ruling: master keeps the fact past `f(o.key = params[:k])`, and this PR must not report where
master was silent. A value the fact does not admit and a target's value drop the fact.

On the round-2 review, two further rulings follow the same rule, that the PR must not report where
master was silent. An `||=` writes only where the attribute is falsey: on a fact that is never
falsey it keeps the fact (`f(o.key ||= "default")` after `o.key.is_a?(Integer)` keeps `Integer`,
which is what Ruby reads), and elsewhere its value is the union of the fact's truthy part and the
right-hand side, run through the same admission; `&&=` is the mirror image. Two writes of one
attribute in one operand are weighed in the order Ruby runs them from the fact the scope held
before it: each moves the type the attribute holds, a write that may not run joins its type with
the one before, and the fact stays where it admits the type the last write leaves
(`f(o.key = 1.5, o.key = 7)` and `f(o.key = nil, o.key ||= 7)` keep it, as Ruby holds `7`).

On the round-3 review the default was inverted, on the same ruling: a fact is dropped only where
the PR weighs the writes of its attribute exactly, and any write it cannot weigh keeps the fact,
master's answer. An attribute target stores its slot of a literal right side (`(o.key, = 7)`); a
splat or nested target, another right side, a value that reads or writes the attribute itself
(`o.key = (o.key || "x")`), a `send` that does not pass one value and an operator write with no
answer cannot be weighed. A block, lambda or `def` body that writes an attribute of the same name
keeps its fact. Where the evaluator threads a call or literal one operand at a time, the facts of an
attribute written more than once, or also in a block, are put back where the operands weighed
together keep them.

## To undo

`OperandChainEffects.after` drops one `(root, attribute)` fact per write; dropping the root's
whole table there, or threading the operand so that it reaches
`IndexedNarrowing.invalidate_chain_after_call`, restores the wider rules (the first two heads of PR
#3848 did the second). Dropping the fact whatever the value is `OperandChainEffects.admits?`
answering false. Typing an `||=` / `&&=` as its right-hand side alone is
`OperandChainEffects.kept_part` answering the value; weighing each write alone is
`OperandChainEffects.drop` starting each write from the fact rather than from `held`. Dropping where a write cannot be weighed is `OperandChainEffects.weigh` not
skipping a nil type; the threaded-path repair is the two `OperandChainEffects.rewritten` calls in
`StatementEvaluator` (`eval_call`, `thread_operand_children`). The sibling, `mutator`,
`unproven_read`, `known_value*`, `or_write` and `two_writes*` examples, the `||=` and two-writes
examples of `spec/rigor/inference/operand_chain_effects_spec.rb` and the paragraph in
`docs/internal-spec/inference-engine.md` pin the current reading.
