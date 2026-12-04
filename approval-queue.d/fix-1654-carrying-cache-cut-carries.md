# A return-memo entry kept under ADR-84 WD6 is completed with the outermost frame's read set, not dropped or refused under a recording

- **PR:** [#3689](https://github.com/rigortype/rigor/pull/3689)
- **Issue:** [#1654](https://github.com/rigortype/rigor/issues/1654)
- **Class:** open-choice
- **Precedent:** [ADR-84](../docs/adr/84-cross-file-return-memo-scoping.md)
- **Decided:** 2026-12-05

## Background

The review of #3689 found that ADR-84 WD6 keeps a `Dynamic[top]` return computed inside a recursion cycle although the recursion guard answered an in-flight frame's re-entry from its summary. The entry's capture window saw the cycle only from its own frame to that frame. With `Cyc#a → b → d → a` typed from `a`, `d`'s entry read only `Cyc#a`, so a file served `d`'s entry was not re-checked after an edit to `b`, which cold analysis then reported. The review offered two fixes: drop such entries as the void-tail walk drops a def inside a cut cycle, or keep no WD6 entry under a recording.

## Options and trade-offs

1. **Drop the entry** (`forget`, as the void-tail walk does). The void-tail walk can drop a def because every def on a cycle answers nil, so what it memoises changes no answer. A WD6 entry's value depends on where it was computed: a later computation of the same key may be more precise. Dropping it in every run brings back #870's blow-up, where nothing in a strongly connected component was memoised and rufo's `formatter.rb` did not finish in 25 minutes. Dropping it only under a recording has the second option's cost.
2. **Keep no WD6 entry under a recording.** The values a recording run serves would then differ from a non-recording run's, the shape the same review rated moderate for `pre_eval:` (`--incremental` reporting what `--no-cache` does not). It would also bring #870's blow-up back to every `--incremental` run.
3. **Complete the read set.** Under a recording, hold each WD6 entry, and each entry whose computation was served a held one, until the outermost frame's capture window closes, then join that window's read set into each. Values and what the memo keeps do not change, so the two modes still agree. The cost is precision: a held entry depends on every read of the outermost return computation, which is wider than the cycle, so an edit there re-checks more files than it needs to.

## Decision

Option 3. It is the only one that keeps both ADR-84 WD6's memoisation and the agreement between a run that records and one that does not. The precision it gives up is a known limit in the PR body: it adds dependencies and removes none. ADR-84 is the precedent: WD2 already makes a hit edge-equivalent to a body walk by carrying the window's read set, and this extends that to an entry whose window a cut left short.

## To undo

`ExpressionTyper#store_computed_return` stops holding, and `consult_and_store_return_memo` stops calling `#complete_cut_carries`. The held entries live in the return-memo slot at index 2, so `ExpressionTyper.current_return_memo` reads the bucket at index 1. `carrying_cache_incremental_spec.rb`'s two recursion-cycle examples are the pins.
