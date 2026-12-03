# SlotLanding answers plain arrays and ranges, `**nil` under a possible keyword answers false, and an empty `**{}` beside a lone Array is left unmodelled

- **PR:** [#3631](https://github.com/rigortype/rigor/pull/3631)
- **Issue:** [#3571](https://github.com/rigortype/rigor/issues/3571)
- **Class:** open-choice
- **Precedent:** [#3627](https://github.com/rigortype/rigor/pull/3627)
- **Decided:** 2026-12-03

## Background

3487-G1 adds `Inference::SlotLanding` and `Inference::SlotDemand` with no consumer but the oracle spec. The design
record (`docs/notes/20261202-v050-design-rbs-dispatch.md` § "WD15") gives each function's arguments and what it
answers in a comment, and leaves three things open: the concrete return values, one cell of rule K, and what to do
with a CRuby behaviour the oracle found that the record does not mention. The brief delegated undecided choices to
the lane.

## Options and trade-offs

- **Return values.** (a) A `Data` class per answer: named readers, one more allocation per landing on the block
  binder's path, which 3487-K1 will call per block. (b) Plain arrays: `fixed` answers `[slots, rest]` (an index or
  `ABSENT` per slot; a half-open `Range` or nil) and `range` answers `[slots, rest, spread_at_one]` (per slot
  `[Range or nil, absent?]`, endless where the supply is unbounded). Taken: the record says "integers and symbols
  only", and a consumer that needs names can wrap it.
- **`keyword_value_lands?(:forbidden, :maybe)`.** The record lists the answers `true | false | :maybe | :error` and
  says `**nil` raises under a keyword supply. Under a supply that may be empty (`**h`): (a) `:error` would read as a
  certain raise, which it is not; (b) `:maybe` would say the Hash may land, which it never does; (c) `false`, the
  Hash lands nowhere on the path that does not raise. Taken, as the answer that cannot produce a finding on correct
  code.
- **An empty `**{}` beside a lone Array.** CRuby spreads `proc { |a, b| }.call([1, 2], **{})` and does not spread
  `proc { |a, b = :d| }.call([1, 2], **{})`: it keeps the spread only for a block whose parameters are all leading
  required ones, and an optional, a rest, a keyword, `**nil` or a `&blk` parameter stops it. (a) Model it with a
  fourth supply kind and a lead-only flag: `&blk` and `**nil` are facts the demand's integers do not carry, for a
  call shape no site computes today. (b) Leave it out of the kernel, say so at `auto_splat?` and `range`, and pin
  the answers in the oracle, so a change in CRuby shows. Taken.
- **`SlotDemand.of_rbs` for `(?)`.** nil, since an `RBS::Types::UntypedFunction` declares no parameter list;
  `OverloadSelector` treats it the same way.
- **Where the files live.** The issue allowed `spec/support/` if a gate rejected a `lib/` file nothing requires.
  None did (`make verify-changed` and `make coverage` pass), so they are in `lib/rigor/inference/` unsigned:
  `rigor sig-gen` can only type their parameters `untyped` until something calls them.

## Decision

The options marked "Taken". The precedent is the WD14 chain's moves (#3627 and its siblings), which settled each
new module's surface in the lane and queued it; nothing here is read by a consumer yet, so each choice costs one
edit to change.

## To undo

Each choice is local to `lib/rigor/inference/slot_landing.rb` or `slot_demand.rb` and the oracle's expectations in
`spec/support/slot_oracle_dimensions.rb`. 3487-K1 (#3533) is the first consumer and the natural place to revise
the return values if the binder wants another shape.
