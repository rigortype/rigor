# The position-index cache holds 8 documents, its token covers every configured file's bytes, and its receipt rows are the IoBoundary reads

- **PR:** [#3629](https://github.com/rigortype/rigor/pull/3629)
- **Issue:** [#3493](https://github.com/rigortype/rigor/issues/3493)
- **Class:** open-choice
- **Precedent:** [ADR-134](../docs/adr/134-read-ledger.md)
- **Decided:** 2026-12-03

## Background

ADR-134 WD7 decides the language server's position-index cache and slice S1 builds its first tier. Three points
the ADR states without a value or a mechanism had to be fixed to write it: retention is "capped by count" with no
count; tier 1 passes when "every path the fold read" still matches its stat pack, and the server has no record of
which paths one fold read; and "every external row is fresh" names rows that slice S3 (#3200) has not filed into a
ledger yet.

## Options and trade-offs

- **The cap.** One slot holds a parse and a scope index whose scopes keep the environment alive. A cap of 1 or 2
  rebuilds on every switch between two files; an unbounded cache is the second unbounded holder #3493 rules out.
  8 covers an editor's visible panes and recent tabs. The memory a slot retains is flat across repeated requests
  on the parser checkout's 2,351-line file (the PR body has the measurement), so the cap bounds the count of
  indexes, each of them bounded by its document.
- **What the token covers.** (a) Only the paths a buffer's fold read: needs a per-fold read set the fold does not
  produce before the ledger (S5a). (b) Every configured file, which is what the buffer fold reads today
  (`discovered_project_index_incremental` digests each configured path): a superset, so a file no request depends
  on still invalidates every index when its bytes move. (b) costs hits and never serves a stale answer. It also
  costs one `File.stat` per configured file on every position request, and a full hash of every configured file
  on every request while each one's mtime is a whole second (WD7's coarse-timestamp rule, until #1586).
- **The receipt's external rows.** (a) None until S3: a plugin that reads a file through `Plugin::IoBoundary`
  while a position is typed would be served across a change to that file. (b) The descriptor rows `IoBoundary`
  already produces for ADR-45, attributed to the slot while its index is built and while a later request types
  against it, and tested with `Cache::Descriptor#fresh?`. A `:stat` row carries its run's recording instant, so
  the receipt keeps the earliest row per file and comparator; otherwise it grows by a row per request.

## Decision

`PositionIndexCache::MAX_ENTRIES = 8`, least recently used first. The world token (`ProjectContext#world_token`)
holds the digest of every configured file in fold order, with the environment and the project scan by identity
and the configuration's content with its `effects:` identity. A slot's receipt is the token plus the
`Plugin::IoBoundary` rows attributed to it. Each takes the reading that serves less: WD7's "only tier 1 serves at
first" already makes a moved digest a miss, so covering every configured byte loses only hits that tiers 2 and 3
(S9) are meant to win back, and the IoBoundary rows are the ones S3 moves into the ledger.

One consequence is pinned rather than decided here: an unsaved edit in another open buffer does not move the
token, so the index is served across it. That is ADR-124 WD2 (the fold reads another file from disk), and the
differential spec compares the served answer with an uncached server's.

## To undo

Change `MAX_ENTRIES` and the one spec that reads it. Narrowing the token to a fold's read set replaces
`WorldToken#files` and `WorldWatch`'s path list; consumers compare tokens and name no member, so none changes.
When S3 lands, the receipt rows come from the ledger and `Plugin::IoBoundary.attributing` at
`PositionIndexCache#with_index` goes. Slice 143-S2 (#3562) reads the fold's bundles through
`DiscoverySeed.fold_for_buffer`, which this PR adds.
