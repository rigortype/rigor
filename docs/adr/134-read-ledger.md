# ADR-134 — One read ledger: fact rows, a world diff, and reuse decided from what was read

Status: **Accepted, 2026-12-02.**

Tracked in: slice F1 #3536; slice F2 #3535; slice F3 #3537; slice F4 #3538; slice S1 #3493; slice S3 #3200;
slice S2 #3551; slice S4 #1654; slice S5a #3552; slice S5b #3181, #1634, #3442; slice S6a #1538, #2092; slice S6b #2930, #2100; slice S6c #3188;
slice S8 #3481; slice S10 #1565; #2457, #3579, #3580.

Grounding: the v0.5.0 incremental design record, `docs/notes/20261202-v050-design-incremental.md`: two
independent proposals, their cross-critiques, a synthesis, a red-team pass with fourteen fixtures (five reproduce
stale answers on master), and a revised synthesis. Measurements on `parser`, Rigor `lib` and Mastodon; the request
scope's figures are in its pull request, #3530. Accepted by the maintainer on 2026-12-02 with WD5–WD8 decided and
WD2–WD4 deferred behind gate G-A (§ "Gate G-A"). WD1 is read as decided because WD5–WD8 use its vocabulary;
that is the coordinator's inference from the ratification, not its wording. WD9 and WD10 were not part of that
ratification and await it, behind O9 and G-A respectively. ADR-49 archetype: deliberative. Stakes: high. A wrong reuse
decision is a wrong answer on a correct program.

## Context

Rigor decides "may this answer be reused" in three places, and each has shipped the same defect: a read its
instrument did not see.

- [ADR-46](46-incremental-dependency-graph.md)'s recorder files edges by hand, at about a hundred sites. An edge
  names a file, but a folded fact is a function of every file that contributes to it. #3181 and #1634 are that
  mismatch: the edge names the first-seen definition's file while the value read is the later-wins def.
- The snapshot is validated by rows that builders reconstruct after the fact.
- A memo hit replays only what its capture window saw ([ADR-84](84-cross-file-return-memo-scoping.md) WD2).

A fourth consumer is due: the language server's per-buffer position index (#3493), whose first proposed key was
unsound.

The red-team pass found four stale answers on master that a diff of folded tables alone would not catch, or that
the cutoff's own comparison hides:

- a `pre_eval:` constant typed through a project method (#3535);
- a cutoff that compares display strings, which two unequal types can share (#3536);
- a parse-affecting magic comment outside every def slice (#3537);
- a compact class header that the per-file index and the fold name differently (#3538).

This ADR is written against those shapes.

## Decision

**A reuse decision is computed from the rows a computation filed while it read, checked against a diff of two
worlds. No consumer keeps a key list of its own.**

The argument is a trace argument. Typing a unit is a deterministic function of four things: its own bytes, the rows
it read, the in-run state [ADR-129](129-type-of-result-memo.md) classifies, and the identities that are rebuilt
whole. Suppose every read is a row, and a row is stale exactly when the entry it names differs between the old
world and the new one. Then a unit whose rows all hold follows the same trace. The argument has four premises, and
each invariant guards one:

1. every read is a row (I1, I4, I6, I9);
2. the two worlds compared are what the old and the new computation read (I2, I3, I5, I5b);
3. a comparison that says "equal" means equal (I2, I11);
4. nothing else varies: no clock, no environment variable, no unrecorded file (ADR-129's closure gates, I10).

What is decided now:

| Working decision | Standing |
| --- | --- |
| WD1 rows and receipts | Decided. It is the vocabulary WD5–WD8 use. |
| WD2 the recording view, WD3 the world registry, WD4 the footprint | Deferred behind gate G-A. The text below is the design G-A tests. G-A's outcome is recorded as an amendment. |
| WD5 carrying caches, WD6 plugin reads, WD7 the server's position-index cache | Decided |
| WD8 the closure and its comparison | Its comparison rule is decided and holds unconditionally (F1, #3536). The closure computed from rows waits for WD3's `World#moved`, and so for G-A. |
| WD9 positions | Deferred behind its own trigger, O9. It awaits ratification and is not decided. |
| WD10 what stays out | Deferred behind G-A. It awaits ratification and is not decided. |

### WD1 — Rows and receipts

A row is `(member, key)` or `(member, key, inner)`: a world member and that table's own key objects.

- A row carries no path, no line and no node identity, and does not say whether the lookup hit.
- A lookup of an absent key files the same row. Absence is a value the diff compares.
- A bucket's presence is the row `(member, key, PRESENT)`, and a table's emptiness is `(member, EMPTY)`, because
  readers branch on both (`call_ladder/refined.rb` returns early on an empty refinement table).
- A whole-table read files `(member, *)`, and a scan of one bucket files `(member, key, *)`.
- A position is read from a positional member, so a site read is its own row.
- One row schema serves the snapshot and a live process. It admits members no bundle folds, and reserves
  `summary(owner, side, name)` for a per-def return summary.
- A **receipt** is what a cached answer stores: its rows (or "all"), its external-input descriptor, and the plugin
  surfaces that answered.

### WD2 — Reads are recorded by a narrow view sealed over each table *(deferred behind G-A)*

Each cross-file member of a seeded `DiscoveryIndex` is sealed in a recording view, and `Scope`'s keyed readers
answer the view under their current names.

- The view is not a `Hash` or a `Set`, so a C-level consumer that takes a table as an argument fails loudly.
- Its public surface is a pinned list, and each method names its row: `[]`, `fetch`, `key?`, `dig` and `include?`
  file the point row before the lookup; `empty?` files `(member, EMPTY)`; enumerating a child view files
  `(member, key, *)`; `scan(site)` files `(member, *)`, and every scan site is listed in a spec with its reason.
  Nothing else exists at the top level (no `each`, `keys`, `any?`, `size`, `count`, `merge`). `==` and `hash` are
  identity.
- A scan that many files reach is replaced by a **projection**: a derived table built in the fold, keyed by what
  the reader asks. A projection a reader builds and memoises for itself moves into the fold, subject to WD3's
  purity rule.
- Fold code reaches a raw table through one accessor, allowed only in the fold's files.
- With recording off, a view read is one method call and one integer test. The same class in logging mode is the
  audit barrier (S2).

**Fallback.** If production views cost more than 1% of allocations with recording off (O1), the views stay
audit-only. A converted member's readers then file rows through `Scope`'s semantic readers, and I1 is enforced by
the deny spec and the audit job.

### WD3 — The world, and one staleness test *(deferred behind G-A)*

A **world** is what the uncached twin of a consumer reads: its seeded tables, the environment's identity, the
plugin surface's identity, the configuration's content, and the external-input descriptor. `World#moved(since:)`
is the entrywise diff of two worlds, or "everything" when an identity differs. A cached answer is fresh when its
rows do not meet the moved rows and its external rows are fresh.

- **The diff is the definition.** A changed set computed from the keys the edited bundles name is unsound: the
  fold's finalize pass derives an extender's singleton entries from the extended module's defs, and re-anchors one
  file's compact headers from another file's declarations. A faster path is legal only per member, and only while
  a spec shows it equal to the full diff.
- **Purity decides what may be re-derived.** Only a part that is a function of the bundles alone is re-derived
  from the snapshot's bundles to rebuild the old world. A part that reads project facts outside the fold, RBS, the
  filesystem, an environment variable or a pre-pass result is **stored**, and the diff compares stored against
  fresh. Re-deriving it would recompute the old world from the new inputs, and the diff would be empty: that is
  #3535.
- **Every part of the world names its validator** in a registry that also covers what is not a discovery member:

  | Validator | Meaning | Parts |
  | --- | --- | --- |
  | `fold` | a pure function of the bundles; re-derived and diffed | the def, method, ancestry, mixin, layout and census tables; the literal constant table; the fold's header anchors (WD4) |
  | `carried` | stored in the snapshot and diffed entrywise | the parameter-inference table; the `pre_eval:` publication |
  | `identity` | rebuilt whole; a change is "everything" | the RBS environment, the plugin surface, the configuration, the synthesized source RBS |
  | `external` | a file input whose every change moves a fingerprint part or a carried row | the dependency-source index, a supplied discovery seed |
  | `file_derived` | built for the analysed file inside its recording window; its builder's reads are the rows | the class-ivar and class-cvar tables, the program-global tables, the published-constant marks |
  | `file_local` | a function of the analysed file's parse | the syntactic members |

  A part identified by a name and a version does not qualify as `external` when its files can change in place.
- **Comparables.** Comparison is exact by default, order included: mixin lists and header nestings are ordered,
  and the order decides which def wins. A member is compared as a set only if the registry lists it as unordered.
  The registry attribute is its own and is not read off `MEMBER_CLASSES`, which calls the mixin lists set-valued. A
  def slot compares its code fingerprint, its **parse context** (the defining file's parse-affecting magic
  comments), its recorded `Module.nesting`, its contest mark and, until WD9, its start line. A typed member
  compares its type by equality.

### WD4 — The per-file index and its footprint *(deferred behind G-A)*

**A file's per-file index is a function of the file's bytes and of the project-world rows in its footprint, and
every footprint row is filed.** The footprint is closed under three reads and no other:

1. **Key correspondence.** An overlay's entry at K is built from the seed's entry at K and the file's own walk. The
   row is filed when typing reads the overlay at K, and checked against the project world's entry at K.
2. **The file's anchor row.** The names the fold settled for the file's own declarations are a projection of the
   fold, keyed by path. The per-file build reads it once per file, in place of adjudicating its headers against
   every class name, so a file names its own classes as the fold names them.
3. **Builder reads.** A builder of a derived table reads the project world through views, so its reads are rows of
   the file it runs for.

A build step that needs anything else, such as every class name or a whole census, reads a projection the fold
built for it. This replaces the first draft's locality invariant ("a per-file entry depends on the project entry at
its key"), which #3538's fixture falsified.

### WD5 — A cache hit carries what its miss read

An engine cache that can be hit while a ledger capture is open takes one of three forms:

1. **Carrying.** One keyed `fetch(key) { compute }` is its sole reader. A miss runs under a nested capture and
   stores the rows with the value; a hit files them into every open capture. An entry stored with no capture open
   is a miss under one. A cache with a nested slot or an audit bypass is split before it converts.
2. **Row-free.** It is declared so, and a static spec shows its compute block cannot reach a view read.
3. **Shut under capture.** It is bypassed while a capture is open.

The rule covers Memo slots, memo fields and memos a Frame holds. It does not reach a memo a plugin holds; that is
WD6's contract. ADR-84 WD2's capture-and-replay is the first carrying cache.

### WD6 — Plugin reads

- A file read or probe through the IO boundary files a row into the ledger, so a capture sees it and a hit replays
  it. A plugin's reads of engine facts go through the views.
- When a plugin's typing hook answers, the ledger gains `surface(plugin_id)`.
- What a stale plugin row costs `--incremental` is [ADR-120](120-incremental-by-default.md) WD1's to say: a full
  baseline. Narrowing it is a later amendment with its own proof.
- **The contract.** A plugin reads the project only through `Scope`, `Reflection`, the fact store, the IO
  boundary, and the declared `watch:` globs of its producers. Any other read, an environment variable included,
  makes it opaque. A plugin that keeps an index of its own revalidates it through the IO boundary's rows, not
  through a fingerprint it computes itself.

### WD7 — The language server's position-index cache

One entry per open document holds the parse, the scope index and its receipt. It is found by the buffer entry's
identity, built and consulted inside the request scope that `Server#dispatch` opens, and holds no run of its own:
no digest run and no resolver memo.

A request passes through up to three tiers:

1. **Stat.** Every path the fold read still matches its [ADR-87](87-null-build-floor.md) stat pack, the
   environment and plugin surface are the same objects, the configuration and effects identity have the same
   content, and every external row is fresh. A moved or racy tuple re-hashes that one file; under strict
   validation every file is hashed. Passing means every input is byte-identical: **hit**, with no fold.
2. **World.** A file's bytes moved; the fold runs and the new world is diffed against the entry's. No moved row:
   hit.
3. **Key.** The entry's rows are tested against the moved rows.

- **Only tier 1 serves at first.** A moved digest is a miss, and the entry is rebuilt. Tiers 2 and 3 are one later
  decision (S9): they serve only when the edit battery passes for the server's world, including the shapes that
  moved an answer without moving a table entry.
- **Criterion.** A hit answers what an uncached request would answer now, under ADR-87's stat premise. The context
  generation is not a key.
- **The pack's instant is the request's start.** A write that lands between the fold's digest and the pack is racy
  and re-hashes on the next request.
- **Coarse timestamps.** Tier 1 extends ADR-87's known coarse-tick exposure to every position request. Until that
  is fixed where it lives (#1586), the server validates strictly when every folded file's mtime is a whole second.
- The fold's refreshed bundles replace the context's, so a file saved once is re-walked once. Later `type_of`
  calls on the cached scopes append the external rows they make.
- Retention is one entry per open document, the latest buffer only, dropped on close and capped by count.

Whether inlay hints become default-on is not decided here. It is a separate decision that waits on O8 and on the
server sending `workspace/inlayHint/refresh`.

### WD8 — The incremental closure

**What holds now and what waits.** The comparison rule below (`refine` compares by equality) holds
unconditionally and lands as F1 (#3536). The closure computed from rows needs WD3's `World#moved` to supply
`moved`, so it waits for G-A; until a family converts, its closure is ADR-46's.

`closure = changed ∪ added ∪ readers_of(refine(moved))`, or the whole project when an identity moved. The
synthesized source RBS is an identity, so an annotation edit that moves its stamp is a whole-project closure, as it
is today. A stale external row is ADR-120 WD1's case, a full baseline.

- `readers_of` is the inverted index the session already builds, keyed on rows. A wildcard row meets any moved row
  under its prefix.
- `refine` is [ADR-89](89-semantic-propagation-gates.md) WD2's cutoff: a def row moved by a body edit is dropped
  when its return and effects are equal at the observed keys. **It compares by equality.** The persisted summary
  is the type, or a key shown injective; a display string is neither.
- Conversion is one table family per pull request. Each family first computes its row closure in shadow, then
  flips and deletes its hand filings, its name-keyed kinds and its producer.
- **A kind is deleted only with the battery row that replaces it**: the edit its introducing issue described must
  be warm-equal-to-cold under rows first.
- Unconverted families keep ADR-46's edges.

### WD9 — Positions *(deferred behind O9)*

The def's start line stays in the def-slot comparable until a differential (O9) shows that every cross-file
position read is a site row. Then it leaves, which is the line ADR-89 WD1 put into the declaration signature. A
body cannot observe its own position through a type, and a spec pins that. An anonymous class's name embeds its
position, so a row whose key holds such a name counts as positional until anonymous classes are named without
one.

### WD10 — What stays out *(deferred behind G-A)*

- A Frame missing from an in-run memo key (#2782 and its relatives): ADR-129's key audit owns it.
- Stat and validation races (#1561, #1586). The cache uses ADR-87's tier and adds no race class. It does widen
  where that tier is trusted, which WD7 states and bounds.
- Rows for RBS reads (#1544), a context-free return summary, a live `type_of` memo, a persisted language-server
  cache, and reuse inside a buffer across versions.
- The engine's own file inputs are gated by a file-access spy over a baseline run (S8), not converted site by site.

### Gate G-A

WD2–WD4 and WD10 are decided when G-A passes and the maintainer ratifies them: F4 has landed, and O1, O3, O4, O6, O12 and O15 are measured (§ "Open
measurements"). A failed measurement amends the decision it bears on: O1 selects WD2's fallback, and a build step
that fails O4 gets a projection or triggers the stop rule.

### Stop rule

The conversion stops after the audit census, with ADR-46's edges kept, if any of these holds:

- a cold `--incremental` run with rows on exceeds ADR-120 G3's budget;
- the census shows wildcard rows firing on most edits;
- a build step fails the footprint invariant and has no projection.

WD5, WD6, WD7 and WD8's comparison rule stand either way.

## Invariants and their gates

| # | Invariant | By construction | Gate that can fail |
| --- | --- | --- | --- |
| I1 | Every typing-time read of a converted member files a row | The sealed view is the only object reachable from a scope, and its surface is pinned | A spec enumerates the view's public methods and fails on one with no row rule; a deny spec over raw access, `to_h`, `deconstruct_keys` and pattern matching; a reachability spec over a sampled scope; fault injection (a view that skips a filing fails the audit); the scan-site list |
| I2 | The validator diffs what the reader read, exactly | No producer; exact comparison unless a member is listed unordered | A property spec over a seeded edit battery: the moved rows are exactly the entries at which two worlds differ, and any fast path equals the full diff. Battery rows: the extend fold, a compact header re-anchored by another file, a swapped mixin order, a magic-comment edit |
| I3 | Every part of the world names a validator that sees every change of its inputs | The registry | The registry spec fails on an unnamed part. Each `carried` and `external` part has examples that prime, edit each input its builder read in a new process, and compare with `--no-cache` |
| I4 | A per-file index is a function of the file's bytes and its filed footprint | WD4's three reads; the view has no `keys` | A perturbation spec per build step: a per-file entry moved only if the project entry at its key or the file's anchor row moved. A name-agreement spec: the names a per-file index gives its own declarations equal the fold's |
| I5 | A bundle is a function of its file's bytes | [ADR-85](85-seed-bundles-and-lazy-def-node-handles.md)'s digest gate | Perturbing file B leaves file A's re-walked bundle equal |
| I5b | A `fold` part is a function of the bundles alone | The registry's purity rule | Re-derive a world from the same bundles under a changed signature file, a changed symlink and a changed environment variable: the worlds are equal or an identity moved |
| I6 | A hit leaves every open capture holding what its miss filed | WD5's three forms | Per carrying cache, a hit inside a fresh capture yields the rows of a recompute; a static reach spec for row-free caches; the `MemoAudit` job |
| I7 | No comparable or key holds a position unless it is declared positional | The registry | A shift spec: a blank line prepended to a fixture file moves positional rows only (after WD9); the differential behind WD9 as a spec |
| I8 | A language-server hit equals an uncached request | Tier 1 compares the bytes the fold reads; the entry lives inside the request scope | A differential spec over a script of edits and saves across two files. ADR-87 rows: a same-size rewrite inside the racy window misses; a write between the digest and the pack misses; a formatter's second write after a save misses; strict mode trusts no tuple. A file-access spy over a build. A spec that reads `reset_world` and requires each field it clears to be in the world |
| I9 | A plugin read is a row, or the plugin is opaque | The IO boundary files into the ledger | A return-memo hit after a plugin read is warm equal to cold; the rows held after a hit equal a recompute's |
| I10 | Cost | The recording-off path is one integer test | Allocations within 1% with recording off; a cold `--incremental` run within ADR-120 G3; a `bench/baseline.json` target |
| I11 | A cutoff's "equal" means equal | The persisted summary is the type or an injective key | A property spec over generated types: unequal types never share a key. Battery rows for a `Struct` option and a String encoding |

`--verify-incremental` cannot see a closure gap, because it never asks for the closure. The edit battery is the
closure's gate.

## Slices

One pull request per slice. "Neutral" means no diagnostic and no inferred type changes. S0 is the request scope of
#3530: each language-server position request is typed inside one digest run and one resolver run.

**Fix track.** Each fixes a stale answer on master, waits for no measurement, and is written in the form the
mechanism keeps.

| Slice | What lands | Kind | Gate | Issue |
| --- | --- | --- | --- | --- |
| F1 | WD8's comparison rule: ADR-89 WD2 persists the return type, or a key shown injective, and compares by equality | Fixes a stale answer; some cutoffs stop firing | I11; the `Struct` and encoding fixtures warm equal to cold; the snapshot's size change reported | #3536 |
| F2 | The `pre_eval:` publication becomes a carried part: stored in the snapshot and diffed entrywise. A moved entry re-checks its readers, or the whole project where no reader edge exists | Fixes a stale answer | The `pre_eval:` fixture warm equal to cold in a new process; the first rows of I3's spec | #3535 |
| F3 | The def fingerprint gains the file's parse context | Fixes a stale answer | The magic-comment fixture warm equal to cold, with rows for `frozen_string_literal`, `shareable_constant_value`, and a constant literal no def slice covers | #3537 |
| F4 | The fold publishes each file's header anchors, and the per-file build reads them in place of adjudicating against every class name. A file whose anchors moved is re-analysed with its dependents | Fixes a stale answer and corrects a cold answer (`self` in a re-anchored compact class) | The compact-header fixture warm equal to cold; I4's name-agreement spec; a corpus diff for the cold change | #3538 |

**Mechanism track.**

| Slice | What lands | Depends on | Kind | Issue | In v0.5.0 |
| --- | --- | --- | --- | --- | --- |
| S1 | WD7, tier 1 only, coarse receipt, inside the request scope; shared by hover, inlay hints, signature help and completion | S0 | Neutral; latency | #3493 (its cache half); supplies #2457's measurement | Yes |
| S2 | The view in logging mode as the audit barrier, with fault injection and the pinned surface (I1); the validator registry and its spec (I3); the footprint (I4) and purity (I5b) harnesses; a census note | none | Neutral, audit only | #3551 | Yes |
| S3 | IO-boundary rows file into the ledger; `surface(plugin_id)` (moved to S10 by [#3663](https://github.com/rigortype/rigor/pull/3663); the decision is that pull request's approval-queue entry); the plugin contract sentence (WD6) | none | Fixes a stale answer | #3200 | Yes |
| S4 | WD5: the carrying cache. The return memo moves onto it, then each cache the census names (landed by [#3689](https://github.com/rigortype/rigor/pull/3689) for the caches whose miss files an ADR-46 read; the row-reading slots convert with their family from S5a, and the decision is that pull request's approval-queue entry) | S2, O5 | Fixes a stale answer | #1654 | Yes |
| S5a | Views over the def-slot family; rows beside the edges; `World#moved` on disk with stored non-fold parts; the row closure in shadow with the seeded battery | S2, S4, F1–F4, G-A | Neutral | #3552 | No; v0.5.x |
| S5b | The flip for the def-slot family; its hand filings, `symbol_fingerprints`, `appeared_symbols` and the `method:` and `toplevel:` kinds deleted, each with its battery row | S5a | Behaviour-changing | #3181, #1634 (def-node half), #3442 | No; the stop rule decides |
| S6a | Methods, visibilities, envelopes and marks, with projections for their scans | S5b | Behaviour-changing | #1538, #1634, #2092 | No |
| S6b | Classes, superclasses and mixins, compared in order | S6a | Behaviour-changing | #2930, #2100 | No |
| S6c | Constants and the typed tables; the ivar-write projection split into a pure fold part and a carrying cache | S6b, O15 | Behaviour-changing | #3188 | No |
| S6d | Censuses and refinements; the declaration signature and `sources` retire | S6c | Behaviour-changing | issue to be filed | No |
| S7 | WD9: the def line leaves the def-slot comparable | S5b, O9 | Smaller closures | issue to be filed | No |
| S8 | The file-access spy over a baseline run, and a recorded reader for what it flags | O16 | Neutral, apart from inputs it newly catches | #3481 | Optional |
| S9 | The server's tiers 2 and 3 | S5a, O7 | Neutral; more hits | issue to be filed | No |
| S10 | Per-entry plugin fact rows ([ADR-88](88-incremental-plugin-fact-soundness.md) WD5); producer caches as carrying caches | S6 | Behaviour-changing | #1565 | No |

The v0.5.0 commitment is F1–F4 and S1–S4. S5a moved out of v0.5.0 with the release's scope cut, so S5a onward
follows G-A on the horizon's schedule. No slice closes #1586 or #1561; they stay with ADR-87.

## Open measurements

Each is defined exactly in the research note.

| # | Question | Decides |
| --- | --- | --- |
| O1 | Do production views cost within 1% of allocations with recording off? | WD2: view or fallback (G-A) |
| O2 | Does a cold `--incremental` run with rows on stay within ADR-120 G3? | S5b, by the stop rule |
| O3 | How far do scan rows fan out, and which reads does today's recorder miss (the S2 census)? | The projection list (G-A) |
| O4 | Does the footprint invariant hold for every per-file build step, under compact headers, added mixin edges, contested slots and `Class.new`? | WD4's form (G-A) |
| O5 | Which caches' misses file a row, and which caches are not one keyed `fetch`? | S4's size |
| O6 | Does every non-fold part's validator see an edit to each input its builder read? | WD3's registry (G-A); any further stale answer to file |
| O7 | Are tiers 2 and 3 worth their cost in an editing session? | S9 |
| O8 | What does a hit cost after S1? | The inlay-hints default (a separate decision) |
| O9 | Is the line safe to drop from the def comparison? | S7 |
| O12 | Is a bundle a function of its file's bytes alone? | I5 (G-A) |
| O13 | What does the recheck pay for the old fold and the diff? | Whether S5 needs a checked fast path |
| O14 | Does the hub edit collapse after S6a? | S6a |
| O15 | Is every folded part a pure function of the bundles? | I5b; which parts are stored (G-A) |
| O16 | Is an in-place edit to a `path:` or `git:` gem seen? (#3579) | S8's first row |
| O17 | Does a plugin-held index go stale in a long-lived server? (#3580) | Whether a fix belongs in the plugin |

## Rejected alternatives

| Alternative | Reason |
| --- | --- |
| The ADR-129 journal as the persisted record | It empties with its capture, validates by identity and keys on nodes |
| A fifth `TypingState` kind for inputs | The ledger is already declared typing state |
| A gateway on `Scope` as the primary recorder | Enforced by name, so a table handed to a helper bypasses it; kept as WD2's fallback |
| A view that is a `Hash` | Read in C without calling an override |
| A stored digest per read key for folded members | The persisted bundles already give the old value |
| Re-deriving the whole old world from the bundles | A part typed against the project outside the fold is recomputed from the new inputs, and the diff is empty (#3535) |
| A stored digest for a per-file derived table | It cannot be checked without re-indexing the consumer |
| The changed set from the edited bundles' keys | Unsound under the finalize pass, on two shapes |
| "A per-file entry depends on the project entry at its key" as the whole invariant | False for a file's own class names, which depend on other files' declarations (#3538) |
| Lazy layered views in place of the per-file merges | Seven rewrites where a perturbation spec per step suffices |
| The server cache's world tier from the first slice | It would serve an entry the server rebuilds today, on shapes the diff has been shown to miss |
| A new racy-window rule for the server | The fix belongs in the stat tier, for every consumer at once (#1586) |
| Bringing plugin-held memos under WD5 | The engine cannot construct a plugin's instance variables; WD6's contract and ADR-88's opacity cover them |
| A key on the context generation | Unsound: a hit would outlive a save the generation does not count |

## Consequences

- A stale answer of the "wrong contributor" class cannot be written for a converted family.
- A hub edit re-checks the readers of the rows that moved.
- A whole-table reader costs precision until it has a projection.
- A plugin that enumerates a discovery table breaks loudly. No shipped plugin does.
- The snapshot grows by the carried parts and by typed return summaries. F1 may stop some cutoffs that fire today
  on equal-looking types. If the size is a problem, an injective digest takes the type's place, and I11's property
  spec is then the only guard against #3536's class.
- F4 changes a cold answer on a correct program, in the direction Ruby resolves the constant.
- WD7's whole-second rule is a heuristic. A fine-grained filesystem holding whole-second mtimes pays a hash of
  every file per request, the safe direction. A coarse mount whose files hold fractional mtimes is not caught until
  #1586 is fixed.
- The edit battery is the closure's only gate, and it is only as wide as the shapes someone wrote. I3's "edit each
  input" examples, I5b and S8's spy are the defence against further channels.

The binding text changes with each slice, not in this ADR's pull request, because nothing here changes behaviour
yet: F1 amends `docs/internal-spec/cache.md` § `return_summaries`, F2 and F3 its `Payload` section, and S1 adds the
position-index cache to `docs/internal-spec/language-server.md` § "The request scope".

## Relationship to other ADRs

- This ADR partially supersedes [ADR-46](46-incremental-dependency-graph.md), family by family as slices S5b–S6d
  land. A converted table family files fact rows and computes its closure from them (WD1, WD8); unconverted
  families keep ADR-46's edges.
- [ADR-84](84-cross-file-return-memo-scoping.md): WD2's capture and replay generalise to WD5's carrying cache.
- [ADR-85](85-seed-bundles-and-lazy-def-node-handles.md): the bundles rebuild the `fold` parts of the old world;
  I5 is its digest gate.
- [ADR-87](87-null-build-floor.md): WD7's first tier is its stat tier.
- [ADR-88](88-incremental-plugin-fact-soundness.md): the fact digest validates `surface` rows.
- [ADR-89](89-semantic-propagation-gates.md): amended. WD2's cutoff stays and compares by equality (WD8, F1); WD1's
  def line would leave the declaration signature under WD9 (S7), which awaits O9 and ratification.
- [ADR-116](116-hot-file-restructuring.md): `Scope`'s keyed readers stay; the validator registry is one more
  attribute beside WD2's member declarations.
- [ADR-120](120-incremental-by-default.md): unchanged. This ADR is the route to its G1, and G3 is its cost bound.
- [ADR-124](124-editor-publish-cross-file-discovery.md): amended. WD7 adds an in-process position-index cache to
  the server whose discovery ADR-124 seeds.
- [ADR-129](129-type-of-result-memo.md): its closure gates guard the trace argument's fourth premise.
