# The Ruby-specific placements in the PHPStan 2.4 respelling of the effect vocabulary

- **PR:** [#3896](https://github.com/rigortype/rigor/pull/3896)
- **Issue:** none
- **Class:** open-choice
- **Precedent:** [ADR-103](../docs/adr/103-effect-labels.md)
- **Decided:** 2026-12-10

## Background

The owner ruled that Rigor 0.5.0's effect vocabulary follows PHPStan 2.4.x. That ruling is the
core of ADR-103 WD21 and is not what this entry asks about. Steins made the same move the same
day in its [ADR-0107](https://github.com/rigortype/steins/blob/master/docs/adr/0107-effect-labels-are-spelled-as-phpstan-spells-them.md), and its old → new table carries over for every spelling the two share. Five
placements had no Steins row, or a Steins row that does not fit Ruby, and were decided here.

## Options and trade-offs

1. **`mutate.instance`.** Steins dissolves its `mutate.instance` into a later slice. Rigor's
   classifier produces it only for a mutated parameter, which is exactly upstream's
   `writes-args`. The alternative, leaving it a taint, would turn proven labels into
   "possibly more".
2. **Bare `mutate` in plugin rows.** Rigor has no label for "some object". rigor-actionpack's
   session, cookie and flash rows could be `writes-this`, because that state hangs off the
   controller's `self`, or `writes-global`, after upstream's `writes-global.session`. They now say
   `writes-this`, which matches how the classifier reads `@items << x`. rigor-activerecord's
   association writers could take all three write roots, which would be a wrong label in the
   proven lane, or none. They now take none and keep their `io.db.*` labels.
3. **`mutate.local`.** The options were to rename it to a Rigor extension (`writes-local`) or to
   remove it. It is removed, matching Steins' S3 and PHPStan's rule that local writes are not
   effects. Every envelope already tolerated it, so no verdict moves.
4. **Retired spellings.** Steins makes them fail closed in declarations and exit 2 in config. Rigor
   keeps WD1's fail-open unknown-label path. A stale bound only drops findings, and
   `effect.unknown-label` names the replacement.
5. **`sleep`.** Only `Kernel#sleep` moves to the root. `Thread#join`, `Queue#pop` and
   `ConditionVariable#wait` stay `io`, as they wait on another thread rather than pass time.

## Decision

Each option above was chosen as the one that keeps the proven lane free of a label the code does
not establish (ADR-5), and as Steins' choice wherever Steins has one.

## To undo

Each item is a row in `data/effects/registry.yml`, `data/effects/core.yml` or a plugin's
`effects.rb`, plus the matching specs. Reverting the session/flash rows to `writes-global` or
adding a `writes-local` leaf is a leaf-level edit and needs no vocabulary bump. Reverting item 4
to fail closed changes `Envelope` and the configuration loader, and it is a behaviour change on
upgrade.
