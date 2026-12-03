# The rows #3541 and #3578 pinned stale are withheld under a new `mutable-value-floor` rule, and two of them move to #601

- **PR:** [#3653](https://github.com/rigortype/rigor/pull/3653)
- **Issue:** [#3541](https://github.com/rigortype/rigor/issues/3541)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-04

## Background

`spec/fixtures/oracle_rows/mut_soundness_matrix.yml` pinned nineteen cells `stale(#3541)` or `stale(#3578)`. The
fix floors the local at the unmodelled use, so seventeen programs no longer report. ADR-135's gate for this
slice says its seven named rows "turn `sound`". The matrix spec lets a silent row be `sound` only when its
`dump_type` admits Ruby's value without a gradual part, and requires every silent row to dump its carrier.
After the floor each carrier reads `Array[Dynamic[Integer]]` or a shape with gradual values, which the harness
calls `withheld(<rule>)`, and no rule in `spec/fixtures/oracle_rows/registry.yml` named this floor.

Two of the nineteen (`d3-undefined-method`, `i7-computed-definer`) still report `call.undefined-method` on the
mutating call itself: a gem method with no signature, and a computed `define_method` on `Hash`. Their notes
said a #3541 fix would leave that finding. The content cell (`h[:a]` folding to a stale value) no longer
reports. A row that reports must stay `stale(#N)` under an open issue, and #3541 closes with this PR.

## Options and trade-offs

- **A new rule, `mutable-value-floor`, and a dump on each row (taken).** The seventeen rows say which mechanism
  keeps them quiet, and each has a control that removes the mutation and shows the dump move. The gate's word
  `sound` is not what the pins say.
- **Pin them `sound` with `no_dump`.** It matches the gate's wording, but a row would then rest on no answer the
  harness reads, and nothing would show the floor had fired.
- **Reuse `opaque-floor`.** That rule's floor widens a hash shape to its nominal; this one keeps the keys
  (ADR-135 WD6), so a reader would expect the wrong answer.
- **The two rows that still report: cite #601 (taken), keep #3541 open, or file an issue.** #601 is where
  `docs/agents/measurement.md` § "CRuby-oracle row states" sends a content-fact row with no issue of its own.
  Keeping #3541 open for a finding its fix was never going to remove would hold the issue on a different
  mechanism. A new issue is the coordinator's to file if the finding should be tracked apart from the umbrella:
  neither row's finding is about a content fact.
- **The hash rows dump the value read, not the carrier.** `frob!` and `stringify_keys!` remove or replace the
  key, and the floor keeps the key set, so `dump_type(h.dup)` answers `{ a: Dynamic[top] }` against Ruby's
  `{}`. That is #3646's residue, which ADR-135's S3 gate item 1 pins in rows of its own, and #3646 is not in
  the registry yet. The three rows dump `h[:a]` and say so in a `note`.

## Decision

`mutable-value-floor` joins `withheld_rules`; #3541 and #3578 leave `open_issues`; seventeen rows read
`withheld(mutable-value-floor)` and two read `stale(#601)` with only `call.undefined-method` in `fires`. No
other row's state, findings or dumps move. #3628 added `unique-borrow-floor` for the rows its fix silenced in the
same way; its entry is still in this queue, so this one names no precedent.

## To undo

Reverting the fix returns the nineteen rows to their earlier pins and removes the rule. If the two residual
findings get an issue of their own, re-point the two rows to it.
