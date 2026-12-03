# P1's boundary: `merged_return_type` moves into `ReturnTranslation` as a public entry, and the probe's keyword `UNMATCHED` becomes `Reach::OVER_LIMIT`

- **PR:** [#3655](https://github.com/rigortype/rigor/pull/3655)
- **Issue:** [#3577](https://github.com/rigortype/rigor/issues/3577)
- **Class:** open-choice
- **Precedent:** [#3627](https://github.com/rigortype/rigor/pull/3627)
- **Decided:** 2026-12-04

## Background

Slice P1 of ADR-116 WD14 moves `Reach`, `ReturnTranslation` and `BlockProbe` out of `rbs_dispatch.rb`, closing #3487.
The design record's module map gives `ReturnTranslation` the public list `translate_return_type` but also puts
`merged_return_type` in it, which the tier itself reads (in `dispatch_one`, `dispatch_interface` and
`declared_singleton_return`) before it builds `Resolved`. The S1 review (#3652) left P1 a second open choice: on the
return path a distributed keyword list no overload takes answered `OVER_LIMIT` (`keyword_reach`), on the probe the same
list answered `UNMATCHED` (`keyword_block_reach`); the reviewer asked P1 to pick one sentinel or document the
difference. Both answers map to no information in `extract_block_param_types`.

## Options and trade-offs

- `merged_return_type` stays a private method of the tier: `ReturnTranslation` keeps one public entry, but the
  `F1-override` mutant of gate C, which plants a `merged_return_type` call in the probe, then raises a `NoMethodError`
  in `BlockProbe` and must be rewritten as a `send` on the tier.
- `merged_return_type` moves into `ReturnTranslation` as a second public entry: the module holds what the design
  record says it holds, the tier names it as `ReturnTranslation.merged_return_type`, and the mutant names the same.
- Keep both sentinels and document that the probe's `UNMATCHED` means "a distributed list no overload takes", unlike
  the return path's: a pure move, but `UNMATCHED` then means two things.
- Answer `Reach::OVER_LIMIT` on the probe too: the module doc's definition of `OVER_LIMIT` (no overload set is a sound
  narrower reading, a distributed list no overload takes included) already describes the probe's case, and
  `UNMATCHED` keeps one meaning (the selection itself reached no overload). `keyword_block_reach`'s body changes by one
  constant; no answer of the tier changes, which gate C checks.

## Decision

The second option and the fourth. `ReturnTranslation`'s public list is `merged_return_type` and
`translate_return_type` (pinned in `rbs_dispatch_layering_spec.rb`), and the probe answers `Reach::OVER_LIMIT` for
the keyword list no overload takes (pinned in `rbs_dispatch/reach_spec.rb`). The precedent is M3 (#3627), which made
the moved module's entries public exactly where the tier reads them.

## To undo

Move `merged_return_type` back into the tier's `class << self`, call it bare from the three tier sites, restore the
`F1-override` mutant's replacement to `merged_return_type(...)` with a `send`, and drop it from the layering spec's
`PUBLIC` row. For the sentinel, set `keyword_block_reach`'s `matches.empty?` exit back to `UNMATCHED`, change the
`reach_spec.rb` example and the `Reach` module doc, and the sentence in `inference-engine.md` § overload selection.
