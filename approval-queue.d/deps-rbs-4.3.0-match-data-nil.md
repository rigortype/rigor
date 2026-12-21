# A MatchData slice with an in-range start drops the nil rbs 4.3 added, and max_by(Float) { } reads Dynamic

- **PR:** [#4109](https://github.com/rigortype/rigor/pull/4109)
- **Issue:** [#4102](https://github.com/rigortype/rigor/issues/4102)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-22

## Background

ruby/rbs#3367 adds `nil` to upstream signatures. Two of those additions changed Rigor's answers on correct code.
`MatchData#[]`'s range and `(start, length)` overloads now answer `Array[String?]?`, so `$~[1..3].size` reported a
possible nil receiver. `Enumerable#max_by`/`min_by` gain a `(?nil) { } -> E?` arm, so `max_by(2.0) { }` lost its
`Array[E]` answer. #4102 asked whether each was a false positive to prevent or a precision loss to record.

## Options and trade-offs

- MatchData: keep the RBS answer. That reports a nil receiver no correct program can hit: every match has slot 0, so a
  start of 0, 1 or -1 is always in range. Alternatively, answer `Array[String?]` when the start is provably within the
  match's slots. The bound is 1 plus the highest bound `$K` on the frame's proven match, and a negative length or a
  non-Integer start keeps the RBS answer.
- max_by: teach the #2429 block fallback to reject a nil-only parameter for an argument that cannot be nil. That
  touches both selection paths, which the dispatch-parity gate holds together. Alternatively, accept `Dynamic[top]`,
  which reports nothing wrong.

## Decision

MatchData: drop the nil for an in-range start (`MatchDataFolding.in_range_slice`), which matches Ruby's `Array#[]`
rule. The binding text is in `control-flow-analysis.md` and `inference-engine.md`. max_by: accept `Dynamic[top]` as a
documented known limit on the PR.

## To undo

Remove `MatchDataFolding.in_range_slice` and its call in `dispatch_receiver_keyed_folder`, and the spec paragraphs.
The `match_data_slices` fixture's lines 66, 74 and 92 then report again on rbs 4.3.
