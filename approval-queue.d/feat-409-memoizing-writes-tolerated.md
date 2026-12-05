# Let every envelope tolerate a memoizing write to the receiver's own ivar, as mutate.self.memo

- **PR:** [#3690](https://github.com/rigortype/rigor/pull/3690)
- **Issue:** [#409](https://github.com/rigortype/rigor/issues/409)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-05

## Background

The owner made this decision on 2026-12-05 and relayed it through the coordinator of the #409 batch; this entry
records it as owner-ratified on that date. The review of the default-on flip found that a memoizing reader marked
`%a{pure}` now warns by default (`@full_name ||= …` reports `mutate.self (ivar-write)`), directly and through a
call edge. On Steep, 9 of the 11 rows the flip added had that shape.

## Options and trade-offs

- **Keep reporting.** Every project carrying `%a{pure}` on a memoizing reader gets a warning on upgrade for a
  method whose callers observe no change.
- **A sibling label `mutate.memo`.** A bound written as `mutate.self` would stop admitting the write it admitted
  before.
- **A leaf `mutate.self.memo` that every envelope tolerates, classified only when every write to the ivar in the
  method is a guarded memo write.** Narrow, and a bound naming `mutate.self` still admits it.

## Decision

The leaf. ADR-103 WD20 records the rule; `Effects::MemoShape` classifies, `Envelope::TOLERATED` tolerates. What the
memoized expression does still counts (a memoized file read keeps `io.fs.read`). `Summary#trivial?` is unchanged,
so the report still lists such methods and `rigor sig-gen` does not start annotating them.

Two refinements from the second review round, on the coordinator's decision by precedent (2026-12-05): a write
whose value the method goes on to mutate or bind (`(@d ||= []) << x`, `list = (@e ||= [])`) is not a memo write,
an `instance_variable_set(:@x, …)` with a literal name counts as a write to `@x`, and a literal `true`, `false` or
`nil` value (`@closed ||= true`) is a one-shot flag, which stays `mutate.self`.

Round 3 (coordinator, 2026-12-05): a memo write whose value is returned (`def f = (@f ||= …)`, `return @h ||= …`)
or read by a non-mutating call (`.freeze`) is a memo write again; and the tolerance does not cross a call edge into
a method that mutates a receiver of unknown owner (`listeners << l` beside a memoizing `listeners`), which then
reads `mutate.self`. That is the conservative rule; tracing the mutated receiver to the memoizing call was not
taken. Round 4: the same applies to the method's own memo writes, which covers a memo filled inside a
value-producing `if`, `case`, `begin` or block and then mutated.

## To undo

Drop `mutate.self.memo` from `Envelope::TOLERATED` to report memo writes again while keeping the finer label, or
remove the classification in `UnitScan#ivar_write_labels` and the registry row (a removal, so it bumps the
vocabulary version and lists the spelling under `retired:`).
