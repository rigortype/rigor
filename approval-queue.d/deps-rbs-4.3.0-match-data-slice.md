# A MatchData slice keeps rbs 4.2's Array[String?] unless the call provably reads past the match

- **PR:** [#4109](https://github.com/rigortype/rigor/pull/4109)
- **Issue:** [#4102](https://github.com/rigortype/rigor/issues/4102)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-22

## Background

ruby/rbs#3367 types `MatchData#[]`'s range and `(start, length)` overloads `Array[String?]?`. Ruby answers nil only
for a start past the last slot or for a negative length. With the new signature, `m[2..].size` on a three-group match
reported a possible nil receiver, which no correct program can hit. #4102 asked whether that was a false positive to
prevent.

## Options and trade-offs

- Keep the RBS answer. Every slice of a correct program reports a possible nil receiver unless it is guarded.
- Drop the nil only where a start is provably in range, using slot 0 plus the highest bound `$K`. The first cut did
  this, and review showed `m[2..3]` and `/(a)(b)/.match(s)[2..]` still reported on correct code.
- Keep rbs 4.2's `Array[String?]` by default. Keep the nil only where the call provably reaches it: a constant negative
  length, or a constant start outside the slots of a match whose group count the engine read. Those counts come from
  the frame's proven match, optional trailing groups included, or from a local bound to `s.match(re)`. This loses
  the nil on a slice the engine cannot place, as rbs 4.2 users already lost it.

## Decision

Keep rbs 4.2's reading by default (`MatchDataFolding.in_range_slice`). Under ADR-5 a false positive on correct code
outranks the false negative. The binding text is in `control-flow-analysis.md` and `inference-engine.md`.

## To undo

Remove `MatchDataFolding.in_range_slice` and its call in `dispatch_receiver_keyed_folder`, and the spec paragraphs.
The `match_data_slices` fixture's in-range slices then report again on rbs 4.3.
