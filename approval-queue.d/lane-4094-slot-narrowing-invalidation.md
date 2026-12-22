# A slot narrowing that may be stale reads gradual, and a listed set of calls keeps it

- **PR:** [#4138](https://github.com/rigortype/rigor/pull/4138)
- **Issue:** [#4094](https://github.com/rigortype/rigor/issues/4094)
- **Class:** open-choice
- **Precedent:** [ADR-135](../docs/adr/135-mutable-value-floor.md)
- **Decided:** 2026-12-22

## Background

The issue asks that a slot narrowing be dropped when the receiver object escapes. It does not say what the slot
reads afterwards, or which calls leave the object alone.

## Options and trade-offs

- Drop the narrowing: the slot reads the receiver's declared value type, which on `Hash[Symbol, Integer?]` reports a
  nil receiver after a call that never cleared the slot.
- Floor it to `Dynamic[top]`: no new nil report. The cost is that true reports are lost after a call that only reads
  the object: `LG.info(h); h[:k].foo_bar_zip` reported the undefined method before and is silent now. A logger,
  `render json: h` and a project method that only reads its argument all floor.
- Follow ADR-135's floor exactly for which calls escape: `puts h` would escape, and the narrowing would rarely survive
  a log line.

## Decision

Floor to `Dynamic[top]` (ADR-135 WD6). A call keeps the narrowing when the effect catalogue says it is a `Kernel` call
that touches only output, when it is a core reader of a value class, when it is an engine probe, or when the object is
only splatted.

## To undo

Replace `SlotNarrowingEscape.floor` with a drop, or remove the `Kernel` borrow. The fixtures
`index_slot_narrowing_escape*.rb` pin both.
