# 134-S4 converts the caches whose miss files an ADR-46 dependency, converts `store_unless_recorded` instead of classifying it, and keeps a carrying cache's read sets in the memo's own table

- **PR:** [#3689](https://github.com/rigortype/rigor/pull/3689)
- **Issue:** [#1654](https://github.com/rigortype/rigor/issues/1654)
- **Class:** scope
- **Precedent:** [ADR-134](../docs/adr/134-read-ledger.md)
- **Decided:** 2026-12-04

## Background

ADR-134's slice table gives S4 "WD5: the carrying cache. The return memo moves onto it, then each cache the census names", sized by measurement O5 ("which caches' misses file a row"). Slice S2's census answered O5 in view rows: 20 labelled slots read a row on a miss, and 7 hold several memos. Nothing files a row before gate G-A, so no reuse decision reads one today. The stale answer #1654 reports is in ADR-46 edges: a memo hit files none of the edges its miss filed. Three things had to be settled to write the slice, and the lane brief delegated the second ("classify it, or convert it").

## Options and trade-offs

1. **Which caches convert.** Converting all 20 row-reading slots now would wrap every miss of the resolution chain's nine memos, the callee index and the constructed-class memos in a capture window with nothing to capture: their computations file no edge, on Rigor's `lib` or on the fixtures. It would also split the seven multi-memo slots ahead of the family conversion that decides their shape. The other reading sizes the slice by what is stale today: the caches whose miss files an ADR-46 read. Two measurements found them, a wrap of every labelled miss in a capture window (13 of 51 labels file one on `lib`) and the carry audit this PR adds (seven labels left a recording short, over the incremental specs' fixtures and `lib`). Twelve labels convert, and `resolution chain relevance`, which carries its edges by hand, converts as well once the audit found a read of its computation those edges do not name; two more carry by hand and two file at every call. The cost of the narrower reading is that a cache whose miss files an edge only on a corpus nobody measured stays unconverted, and that the row-reading slots convert later, one family at a time.
2. **`RbsDispatch#store_unless_recorded`.** It stored only an answer whose capture window stayed empty and computed any other again on every call, which is sound and matches none of WD5's three forms. Classifying it would have meant a fourth form in the binding text for two memos. Converting it puts both on `CarryingCache`: an answer is stored with its read set and replayed, the slot stops keying on whether the thread records, and a recording run stops recomputing the answers that file an edge. `recording_memo_parity_spec.rb` compares the recorded dependencies with a run in which no carrying cache serves a hit, byte for byte.
3. **Where a read set lives.** A wrapper object per entry or a cache class per table would add an object to every memo table of a run that records nothing, on the per-dispatch path. Keeping the read sets in the memo's own table under a sentinel key (`CarryingCache::READ_SETS`), as the return memo keeps `RETURN_MEMO_REFUSED` in its per-def table, costs nothing until a recording stores one. Its price is that code enumerating such a table must skip the key; no converted table is enumerated.

## Decision

The narrower reading for the first, conversion for the second, and the sentinel key for the third. ADR-134 is the precedent for all three: WD5's rule is about a cache "that can be hit while a ledger capture is open" and what its miss read, and the only reads a capture holds today are edges, name-keyed entries and plugin rows; the ADR converts table families one pull request at a time from S5a, which is where a row first exists to carry. The allocation A/B with nothing recording moved by +2,918 to +6,773 objects in 89.2M.

## To undo

A row-reading slot converts by routing its table through `CarryingCache.fetch` (or `hit?` and `keep`), with no change to the cache itself; S5a's family conversions are where that is due. To restore `store_unless_recorded`, bring back the method and the `recording` term of `ancestor_memo_slot`'s key from this PR's parent; the two memos' call sites are the only users. Moving the read sets out of the table changes `CarryingCache.hit?` and `.keep` alone.
