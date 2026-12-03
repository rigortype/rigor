# The reflective-call seam's role table, chain boundary and matrix pin form, as S0 lands them

- **PR:** [#3619](https://github.com/rigortype/rigor/pull/3619)
- **Issue:** [#3550](https://github.com/rigortype/rigor/issues/3550)
- **Class:** open-choice
- **Precedent:** [ADR-132](../docs/adr/132-reflective-call-view.md)
- **Decided:** 2026-12-03

## Background

ADR-132 S0 lands `Rigor::Source::ReflectiveCall` with no consumer, the `Spellings` role table, the spelling matrix
and the source ratchet. The ADR fixes the shape (WD1, WD2, WD4, WD5) but leaves four readings open: which roles the
table holds and with which members, where a handle chain stops, how a matrix cell is pinned, and how the ratchet
counts. The declaration-producers gate also stops on the table, because two roles list visibility and mixin
selectors.

## Options and trade-offs

- **Roles.** Only the eight WD4 names; or those plus the halves and neighbours the engine already distinguishes
  (the issue asks to widen the table now, while it has no consumer). A wider table costs nothing at runtime and
  saves each later slice a table edit; a role nobody reads yet is the risk.
- **`DEFINERS`.** `{define_method}` only, with `SINGLETON_DEFINERS` beside it as WD4 lists them; or both, as six
  of the engine's own `DEFINERS` constants hold. A consumer that wants both writes the union.
- **Chain boundary.** Read `to_proc` as transparent, or break the chain at every wrapper but `bind`.
- **Matrix pins.** Pin every cell's answer literally (about 3,500 values), or pin a digest of every answer per
  column plus the cells that differ from the direct call, each with the reason ADR-132 names for its category.

## Decision

- The table holds the WD4 roles plus `INSTANCE_EVALUATORS` / `MODULE_EVALUATORS` (whose union is
  `BLOCK_EVALUATORS`), `FRAME_ACCESSORS`, `REMOVERS`, `ATTRIBUTE_DEFINERS`, `ATTRIBUTE_WRITERS`, `IVAR_READERS`,
  `IVAR_REMOVERS`, `CVAR_WRITERS`, `CONST_READERS`, `CONST_REMOVERS`, `CLASS_VISIBILITY_SETTERS`, `CONST_VISIBILITY_SETTERS`, `MIXERS` and
  `NAME_QUERIES`. Each member is the spelling some site in `lib/` recognises today for that role, and a spec
  witnesses that Ruby 4.0.5 defines it. `class_variable_get` has no role: no site reads it today.
- `DEFINERS` is `{define_method}`; `SINGLETON_DEFINERS` is `{define_singleton_method}`.
- A chain is read through `bind` only; `curry`, `unbind` and `to_proc` end it (the ADR's criterion names the first
  two; `to_proc` is left out until a consumer needs it). `Method` has no `yield`, so the invokers are `call`, `[]`
  and `===`. `&:m` reports `via: :symbol_block`.
- A matrix column pins a 12-hex digest of all its answers and the `{row => receivers}` cells that differ from the
  direct call, with a category reason (S1/S2/S4/S5/S6, D1/D2, WD3); a reviewer may replace one with an issue.
  `tool/reflective_spelling_matrix_pins.rb` regenerates the pins and keeps written reasons.
- The ratchet counts what `spec/support/reflective_spelling_scan.rb` documents. It reads 146 sender literals today
  (139 in recognising rows, the rest in WD3's genuine-`send` check and type-level folding), not the ADR's "about
  116" of 2026-11-12: sites have been added since.

- `spec/rigor/declaration_facts/producers.yml` gains a row for `ReflectiveCall::Spellings` saying it holds names
  only and derives no declaration context, as [#1811](https://github.com/rigortype/rigor/pull/1811) recorded `RefineCensus::VISIBILITY_CALLS`.

- WD5's paired-column assertion (#2167: the ivar census and the block-self narrowing must answer alike) is
  deferred to 132-S4. `DefineMethodBlockSelf` recognises no `send`, so it has no ratchet row and no column to pair
  with `CensusForeignBlock`'s; S4 is the slice that teaches it `send(:define_method)`, and adds the column and the
  pair together.

## To undo

Each role is one line of `lib/rigor/source/reflective_call.rb` and no consumer reads one yet. A different pin form
rewrites `spec/support/reflective_spelling_matrix/pins.rb` and the matrix spec's two examples. Nothing else depends
on these choices until 132-S1.
