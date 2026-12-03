# The `ParameterShape` sites row is deleted with the class, and the binder keeps its two floors

- **PR:** [#3637](https://github.com/rigortype/rigor/pull/3637)
- **Issue:** [#3533](https://github.com/rigortype/rigor/issues/3533)
- **Class:** open-choice
- **Precedent:** [#3631](https://github.com/rigortype/rigor/pull/3631)
- **Decided:** 2026-12-03

## Background

3487-K1 makes `BlockParameterBinder` and `BlockAutoSplat.tuple_table` ask `SlotLanding.fixed` where a block's
positional values land. #3631 (3487-G1) left a sites table with three rows for these two files: two `stale(#3533)`
rows, which K1 flips to `sound`, and a `sound` row comparing `BlockAutoSplat::ParameterShape#splats?` with
`SlotLanding.auto_splat?`. The design record says `SlotDemand` replaces `ParameterShape.of` and `.of_arity` and
`auto_splat?` replaces `splats?`. It does not say what becomes of the third row, nor how much of the kernel's
answer the binder should start using.

## Options and trade-offs

- **The third row.** (a) Keep `ParameterShape` as a wrapper over the kernel so the row survives: a row that
  compares the kernel with itself, and a second projection of a parameter list beside `SlotDemand`. (b) Delete
  the class, the row and its adapter. Taken: the row's site no longer exists, the slot oracle already holds
  `auto_splat?` and `SlotDemand.of_block` to CRuby, and the row's six extra lists (`|a,|`, `|a, &b|`, `|a, k: 1|`,
  `|a, **nil|`, `|a; b|`) are in the oracle's layer 2. The table loses 78 pinned shapes that proved nothing new.
- **A slot no value lands in.** (a) Bind `nil` to a required or trailing slot and the default's type to an optional
  one, as Ruby does. That is new behaviour on every short yield, and a `nil` the block never sees wherever the RBS
  under-declares the yield. (b) Keep `Dynamic[top]`, which the binder has always bound there. Taken.
- **The rest.** `fixed` answers the range of values a rest collects. (a) Bind a Tuple of them. (b) Keep
  `Array[Dynamic[top]]`. Taken: #3533's rows are about the fixed slots, the adapter does not compare the rest, and
  the supply is the flat `required + optional` list, whose count is not the count yielded (Y1, #3485).
- **Numbered parameters and `it`.** Their landing is the identity, so the kernel call changes no answer. Taken:
  all three forms go through one `#land`, so no form computes a landing itself. A block that is supplied no
  value skips the call. The allocation A/B is +0.01% over `lib` in three runs.

- **A block type that yields a varying number of values** (review round 1). The probe hands the binder the
  `required + optional` list, and the first push read its size as the count yielded. For a block type with an
  optional, rest or trailing positional that is wrong, and a trailing slot then bound a precise type from the
  wrong value: `{ |a = 0, z| z.upcase }` over `(Integer, *String)` reported `upcase` on `Integer`. (a) Thread
  the whole `BlockSignature` to the binder: that is Y1 (#3485), ratified out of v0.5.0, and edits every block
  entry builder. (b) Floor every trailing slot whenever the list might vary, with no word from the supplier:
  the binder cannot tell, so it would floor the fixed case the issue asks to fix. (c) The supplier marks the
  list: `VaryingBlockSupply`, an `Array` subclass carrying `fewest` and `most`, which every caller passes
  through untouched. The binder asks `SlotLanding.range` and binds a slot only where every count lands the same
  index there; a trailing slot whose index moves, or that a count leaves empty, binds `Dynamic[top]`. Required
  leading slots bind by position as before K1. Taken: it only says less than the first push, the fixed-count path is
  unchanged, and the flat supply is the reason it cannot say more. Its cost is an `Array` subclass as a
  side channel, which two list transformations and two agreement checks now have to respect; it goes when Y1
  hands the binder a `BlockSignature`.

- **An optional block parameter a count can leave to its default** (review round 2, the maintainer's ruling
  relayed by the coordinator). Before K1 and after round 1, `|a, b = 0|` over `(Integer, ?String)` bound `b` to
  `String`; when one value is yielded Ruby has `0`, and `b.bit_length` drew a false `call.undefined-method`.
  The same holds for `|a = "s", z|` over `(Integer, *String)`. Taken: such a slot binds `Dynamic[top]`. The
  cost is precision on a correct and common spelling: `|a, b = nil|` over `(Integer, ?String)` no longer reads
  `b` as `String`. The default's own type would win it back as `String | nil`, which is the "unfilled optional"
  limit in the PR. A required leading slot a short yield leaves `nil` keeps its listed type, as before K1.

## Decision

The options marked "Taken". #3631 settled the table's format and said the PR that fixes a site flips its row; this
extends that to the row whose site the same PR deletes. The two floors are the brief's instruction ("the index, or
the `Dynamic[top]` floor for ABSENT") and are listed under "Known limits" in the PR.

## To undo

Restoring the row needs `ParameterShape` back, or an adapter that drives `BlockParameterBinder` with a lone Tuple
per parameter list and reads whether it spread. The floors are each one expression: `positional_type_at` in
`block_parameter_binder.rb`, the `nil` in `BlockAutoSplat.tuple_table`, and `bind_rest`. `VaryingBlockSupply`
(`block_signature.rb`) is built by `VaryingBlockSupply.of` from `RbsDispatch.translate_block_positional_params` and read in
`BlockParameterBinder#varying_landing`; `ClassKeyedBlockParams.rebind`, `StatementEvaluator#with_inject_accumulator`
and the probe's two agreement checks keep it. Y1 replaces all of it.
