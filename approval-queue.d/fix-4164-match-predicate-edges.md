# A failed one-line match condition answers a gradual type rather than the `Integer?` the issue asked for

- **PR:** [#4366](https://github.com/rigortype/rigor/pull/4366)
- **Issue:** [#4164](https://github.com/rigortype/rigor/issues/4164)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The issue asked for `y` to read `Integer?` after `if v in Integer => y; end`. Built that way, correct programs were reported with `call.possible-nil-receiver`: `if pair in [a, b]` over a pair the engine knows to be a tuple, and `if v in Integer => y; end; y + 1` where `v` is always an Integer for a reason the types do not show. The fix ships in a patch release, which must not add reports on correct programs.

## Options and trade-offs

- Answer `Integer?`: the type the issue asked for, and it reports the `nil` receiver where the match does fail, but also on correct programs.
- Exempt matches the subject's type proves and answer `Integer?` elsewhere: still reports a correct program whose match always succeeds for a reason outside the types.
- Keep `Integer?` and withhold the `nil` with the popped-element mark: only `call.possible-nil-receiver` reads that mark, so a declared `Integer` return still reports.
- Answer `Dynamic[Integer?]`, and keep the binding for a proven match: no rule reports from the name, and `y.nil?` / `unless y` are no longer folded. It loses reports on the name, such as a misspelled method after the `if`.

## Decision

The gradual answer, with a proof limited to a bare name and an array of bare names over tuples of that length. A missed report costs less here than a report on a correct program. Revisit when: a minor release, which may add reports, can report the possible `nil`.

## To undo

Drop the wrapper in `MatchPredicateEdges.gradual` and move the types pinned in its spec. Nothing else depends on the choice.
