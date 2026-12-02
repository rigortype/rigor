# One read ledger for incremental runs, memos and the language server's index cache

Status: design record. Written 2026-12-02 against Rigor v0.4.9, code and ADRs read at `origin/master` `56b1b2e9f`.
§ "The decision" is the draft of ADR-134, which the maintainer accepted on 2026-12-02 with WD1 and WD5–WD8 decided
and the rest deferred (§ "Decisions ratified 2026-12-02"). Everything else is a research note with no design
commitments.

Related notes: [v1.0 horizon and v0.5.0 roadmap](20261202-v050-design-horizon.md),
[mutable-value floor](20261202-v050-design-mut.md), [references and rename](20261202-v050-design-rename.md),
[definition](20261202-v050-design-definition.md), [RbsDispatch](20261202-v050-design-rbs-dispatch.md),
[context-free return measurements](20261202-v050-design-callee-summary.md).

## How this was produced

Two independent consults (Opus 5.5 at xhigh effort and Fable 5.2) wrote design proposals for #3493, and each
critiqued the other. A Fable 5.2 synthesis at xhigh effort merged them into a first ADR draft. An adversarial red
team (Opus 5.5) attacked that draft with two-version fixtures run warm and cold on master, and a v2 synthesis folded
the red team in. This note records v2; § "Appendix: red team" summarises the attacks. The programme changed nothing
in the repository, issues or PRs, except the four issues it filed from the red team: #3535, #3536, #3537 and #3538.
The probe scripts, fixtures and raw runs were scratch and are not preserved.

Evidence markers: **[V]** verified by the synthesis (a `file:line` at `56b1b2e9f`, a `git grep`, or a probe it ran);
**[P]** a proposal's or pull request's measurement, not re-run; **[R]** reproduced by the red team; **[RC]** read in
code by the red team; **[I]** inferred.

## Decisions ratified 2026-12-02

Ratified by the maintainer in chat (see the [horizon note](20261202-v050-design-horizon.md), decisions 5, 6 and 12):

- ADR-134 is the read ledger, and it is **accepted**, not held in Draft for the open measurements.
- Decided: WD1 and WD5–WD8.
- Deferred behind gate G-A: WD2, WD3, WD4 and WD10. Deferred behind O9: WD9.
- 134-F1–F4, S1 and S4 proceed.
- 134-S5a moves out of v0.5.0 to v0.5.x (#3552).

## Summary

S0 is done: PR #3530 types each language-server position request inside a request scope opened in
`Server#dispatch`, holding `Cache::FileDigest.with_run` and `Inference::DefNodeResolver.with_run`, and releases the
run-scoped slots when the request ends.

What the red team changed:

1. **A diff of folded tables is blind to more than the first draft allowed for.** The red team found five stale
   answers on master; three of their causes would have escaped the first draft's diff: a `pre_eval:` constant typed
   through a project method (#3535), a magic comment outside every def slice (#3537), and a file whose own class is
   named differently by its per-file index and by the fold (#3538).
2. **The old world may be re-derived only where it is a pure function of the bundles.** Every other part is stored.
   Re-deriving everything is what made #3535 invisible.
3. **The first draft's locality invariant is false on master** for compact class headers. A footprint invariant
   (WD4) replaces it, with a gate that fails today.
4. **Three clauses of the first draft opened holes**: a view surface without `empty?`, "set-valued" comparison of
   ordered mixin lists, and a stat pack taken outside a digest run. All are closed in the text; the third is also
   closed in code by #3530.
5. **The language server's world tier leaves the first cache slice.** It was the one place the design would have
   introduced a stale answer the server does not have today. It moves to S9, behind the battery.

Earlier corrections to the consult brief stand: six of "the seven non-fold members" are per-file derived tables; the
stat tier is [ADR-87](../adr/87-null-build-floor.md)'s; the recorder is a narrow view; and only S1–S4 pay for
themselves without a gate.

## Findings

### Agreed by both proposals

- A read is recorded as a row `(member, key[, inner])` that names a fact, not a file; a miss files the same row as a
  hit. A whole-table read files a wildcard row and needs a projection to stay precise; a site read is its own row.
- #3181 and #1634 come from attribution: the edge names the first-seen `path:line` while the value read is the
  later-wins def (`lib/rigor/scope/discovery_index.rb:143-146` [V]).
- One staleness test serves every consumer, and nothing is digested on the read path.
- The ADR-129 journal is not the persisted record (`lib/rigor/typing_state.rb:712`, `:346-357` [V]);
  `DependencyRecorder`'s ledger stays (`lib/rigor/analysis/dependency_recorder.rb:22`, `:72`, `:93` [V]).
- ADR-89 WD2 stays as the cutoff on body rows. A memo hit must leave what its miss read; plugin `IoBoundary` reads
  ride the same stream.
- The Frame-key class stays with ADR-129's key audit. The `type_of` memo is not revived; it stopped on payoff.
- #3493's first cache is coarse; its criterion is "a hit equals an uncached request in the same server state".
  `generation` is not a key (`lib/rigor/language_server/project_context.rb:208` [V]).
- Order: run scope, cache, audit census, then the def-slot family as the deciding slice with a stop rule.

### Settled by evidence

| # | Question | Evidence | Answer |
| --- | --- | --- | --- |
| E1 | Run scope before the cache, and does it hold on Rails? | PR #3530 [P]: `parser` hover 2.49 s / 5.82M allocations / 8,887 parses to 0.62 s / 0.51M / 42; Mastodon `status.rb` with the Rails plugins 1.00 s / 1.62M / 926 to 0.55 s / 0.54M / 40; same answer hashes. Load average 30–100, so counts are the figures. | Yes; a hover is still about 0.5 s, so the cache has a case |
| E2 | Is the file-keyed edge the defect? | A consult measurement and a #3181 reproduction [P] | Yes |
| E3 | May the changed set come from the keys the edited bundles name? | [P]: an edit to `finder.rb` moves two rows keyed `"ApplicationRecord"`. `compact` [R]: an edit to `wrap.rb` moves entries keyed `Outer::Leaf`, which only `leaf.rb` names. | No; "moved" is the full diff |
| E4 | Is a world diff affordable? | [P]: diff 32–73 ms, old fold 80–90 ms | Yes, for pure folds |
| E5 | Is a hit free if the fold is the check? | [P]: fold 90 ms at 1,293 files; one stat per file 1.4 ms | No; the stat tier goes in front |
| E6 | Can the recording view be a `Hash` subclass? | The Fable critique [P] | No |
| E7 | Do file-granular rows help the language server? | [P]: 42 of 56 files read, +20.6% allocations | No |
| E8 | Are code-reading predictions reliable? | [P], and a red-team fixture that did not build the case it was written for | No; each [I] needs its measurement |
| E9 | What are "the seven non-fold members"? | [V]: `class_ivars` exists only on the per-file index and holds another file's write; `param_table` is in the snapshot (`lib/rigor/cache/incremental_snapshot.rb:297`) | Six per-file derived, one carried |
| E10 | Is the uncached request digest-authoritative? | `lib/rigor/cache/file_digest.rb:80`, `lib/rigor/inference/scope_indexer.rb:6108`, `:6113` [V]; under #3530 digests are taken once per request | Yes |
| E11 | Can bundles be compared by identity? | `project_context.rb:334`, `lib/rigor/protection/discovery_seed.rb:83-91` [V]: a file saved since is re-walked into a fresh bundle per request | No |
| E12 | Does a shipped plugin read a raw discovery table? | `git grep` over `plugins/` and `examples/` [V] | No |
| E13 | Is the cutoff's comparison injective? | `wd2_structkw`, `wd2_enc` [R]: unequal return types share a `describe(:short)` (`lib/rigor/analysis/runner.rb:881` [V]); four collision classes [RC] | No; #3536 |
| E14 | Is the `pre_eval:` publication an external input? | `pre_eval_typed` [R]; the fingerprint digests only the listed files' bytes (`incremental_snapshot.rb:475-481` [V]) | No, it is typed against the project; #3535 |
| E15 | Does a def's slice hold everything its parse depends on? | `magic_enc` [R] | No; #3537 |
| E16 | Does the first draft's locality invariant hold? | `compact` [R]: the per-file build adjudicates headers against every class name (`scope_indexer.rb:158` [V]); the fold uses the raw declared set (`:6964-6971` [V]). A 240-pair synthesis probe passed only because none of its edits changed the set of declared classes. | No; #3538 |
| E17 | Do readers branch on a table's cardinality? | `lib/rigor/inference/call_ladder/refined.rb:56` and `in_effect_refinements/scope_reads.rb:162` return early on `discovered_refinements.empty?` [V]; master is correct only because a name-keyed edge is filed first (`refined.rb:52` [V]) | Yes; `empty?` must file a row |
| E18 | Is a stat pack's instant safe in the server? | `recording_instant_ns` is the run's instant, or the call's moment outside a run (`file_digest.rb:173-175` [V]); a run memoises validation stats (`:166-171` [V]) | Yes, if the entry is built inside the request scope and keeps no run alive |

### Still open

| # | Question | Measurement | Decides |
| --- | --- | --- | --- |
| O1 | Views affordable with recording off? (estimated 1.7% on one index build [P]) | `tool/engine_alloc_ab.rb`, views over the def-slot family, `--no-cache --workers=0`, Rigor `lib` and Mastodon; pass within 1% allocations | View or gateway (WD2) |
| O2 | Recording cost with rows on | Cold `--incremental` into an empty cache, S5a against master, lower of five; bound ADR-120 G3, +10% | S5b, by the stop rule |
| O3 | Scan-row fan-out; reads today's recorder misses | The audit barrier (S2) over integration fixtures and a Mastodon sample | Projection list; urgency of S6b–d |
| O4 | Does the footprint invariant hold per build step? | Edit another file, rebuild F's index, count entries that moved while neither the project entry nor F's anchor row did; edits include a compact header, an added `include`/`extend`, a contested slot, a `Class.new` superclass | S5's form |
| O5 | Which caches' misses file a row? | From O3, per Memo slot, memo field and Frame-held memo; Prism reachability of a view read from each compute block; list caches that are not one keyed `fetch` | S4's size |
| O6 | Does every world part's validator see every change? | Mastodon with `pre_eval:` and `parameter_inference: true`, plus a `path:` gem: for each non-fold part, edit **each input its builder read** | A "nothing" is a stale answer to file; run before S5 |
| O7 | Are the server's world tier and key rows worth it? | Replay an editing session on `parser`'s `default.rb`; count misses caused only by a save that moved no row the entry read | S9 |
| O8 | Hit cost after S1 | Hover and a 60-line inlay request on an unchanged buffer, Mastodon and `parser` | The inlay default |
| O9 | Can the line leave the def comparison? | Cold against cold: prepend a blank line to each file X; every other file whose diagnostics change must hold a site row on X's defs | S7 |
| O12 | Is a bundle a function of its file's bytes? | Re-walk each file after perturbing another | I5 |
| O13 | Old fold plus diff inside the recheck | `tool/engine_warm_ab.rb`, Mastodon leaf and hub; bound 10% of the leaf recheck | Whether S5 needs a fast path |
| O14 | Does the hub edit collapse? | `tool/engine_warm_ab.rb`, Mastodon hub after S6a; expected 311 files to single digits | S6a |
| O15 | Is every folded part a pure function of the bundles? | Re-derive a world under a changed `sig/` file, symlink, and environment variable: equal world or a moved identity | I5b |
| O16 | Is an in-place edit to a `path:`/`git:` gem seen? (A12, not run) | Prime, edit a gem file without a version bump, compare warm with `--no-cache` | Whether to file it; S8 |
| O17 | Does a plugin-held index go stale in the server? (A13b, not run) | With `rigor-actionpack`, rewrite a template to the same size with its mtime restored, then hover its controller | Whether to file it against the plugin |

The first draft's O10 and O11 are answered by E13 and E1, hence the gap in numbering.

## The decision, as an ADR draft

ADR-134, accepted 2026-12-02 with the deferrals above. When the synthesis was written the highest ADR on
`origin/master` was [ADR-133](../adr/133-adr-status-decision-and-pointers.md). It partially supersedes
[ADR-46](../adr/46-incremental-dependency-graph.md), generalises [ADR-84](../adr/84-cross-file-return-memo-scoping.md)
WD2, changes [ADR-89](../adr/89-semantic-propagation-gates.md) WD2's comparison and later removes its WD1 def line,
and adds a cache to [ADR-124](../adr/124-editor-publish-cross-file-discovery.md)'s server.
[ADR-120](../adr/120-incremental-by-default.md) is not amended; this is the route to its G1. The synthesis proposed
holding the draft `Proposed`; the ratification accepted it instead, with the deferred clauses decided later, and each
partial-supersession mark lands with the slice that makes it true.
Tracked in #3493, #1538, #3181, #1634, #1654, #3200, #2930, #2092, #2100, #3442, #2457, #3535–#3538. Archetype:
deliberative ([ADR-49](../adr/49-adr-authoring-guidelines.md)). Stakes: high; a wrong reuse decision is a wrong
answer on a correct program.

**Context.** Rigor decides "may this answer be reused" in three places, and each has shipped the same defect, a read
its instrument did not see: ADR-46's hand-filed edges name a file while a folded fact depends on every contributing
file; the snapshot is validated by rows builders reconstruct after the fact; a memo hit replays only what its capture
window saw. A fourth consumer is due, the server's per-buffer scope index.

**Decision.** A reuse decision is computed from the rows a computation filed while it read, checked against a diff of
two worlds. No consumer keeps a key list of its own.

The argument is a trace argument. Typing a unit is a deterministic function of its own bytes, the rows it read, the
in-run state ADR-129 classifies, and the identities rebuilt whole. If every read is a row, and a row is stale exactly
when its entry differs between the old and the new world, a unit whose rows all hold follows the same trace. Its
premises: every read is a row (I1, I4, I6, I9); the two worlds compared are what the old and new computation read
(I2, I3, I5, I5b); "equal" means equal (I2, I11); nothing else varies, no clock, environment variable or unrecorded
file (ADR-129's closure gates, I10).

### WD1 — Rows and receipts

A row is `(member, key)` or `(member, key, inner)` over a world member and that table's own key objects. It carries
no path, line or node identity and does not say whether the lookup hit; an absent key files the same row, and absence
is a value the diff compares. A bucket's presence is `(member, key, PRESENT)`, a table's emptiness `(member, EMPTY)`,
a whole-table read `(member, *)`, a one-bucket scan `(member, key, *)`. A position is read from a positional member,
so a site read is its own row. The same rows serve the snapshot and a live process, and the schema reserves
`summary(owner, side, name)` for a per-def return summary. A **receipt** is what a cached answer stores: its rows (or
"all"), its external-input descriptor, and the plugin surfaces that answered.

### WD2 — A narrow view sealed over each table

Each cross-file member of a seeded `DiscoveryIndex` is sealed in a recording view; `Scope`'s keyed readers keep their
names. The view is not a `Hash` or `Set`, so a C-level consumer fails loudly. Its surface is pinned:

| Method | Row |
| --- | --- |
| `[]`, `fetch`, `key?`, `dig`, `include?` | the point row, filed before the lookup; a nested level answers a child view |
| `empty?` | `(member, EMPTY)` |
| enumeration of a child view | `(member, key, *)` |
| `scan(site)` | `(member, *)`; every site listed in a spec with its reason |

No `each`, `keys`, `any?`, `none?`, `size`, `length`, `count` or `merge`; `==` and `hash` are identity. A scan many
files reach becomes a **projection**, a derived table built in the fold keyed by what the reader asks, subject to
WD3's purity rule. Fold code reaches a raw table through one accessor allowed only in the fold's files. Sealing
happens per process after the seed arrives. With recording off a read is one method call and one integer test; the
same class in logging mode is the audit barrier. **Fallback:** if views cost more than 1% of allocations with
recording off, they stay audit-only and readers file rows through `Scope`'s semantic readers.

### WD3 — The world, and one staleness test

A **world** is what the uncached twin of a consumer reads: seeded tables, the environment's and plugin surface's
identities, the configuration's content, and the external-input descriptor. `World#moved(since:)` is the entrywise
diff of two worlds, or "everything" when an identity differs. A cached answer is fresh when its rows miss the moved
rows and its external rows are fresh.

- **The diff is the definition.** A changed set from the keys the edited bundles name is unsound: the finalize pass
  derives an extender's singleton entries from the extended module's defs, and re-anchors one file's compact headers
  from another file's declarations. A faster path is legal per member only while a spec shows it equal to the diff.
- **Purity decides what may be re-derived.** Only a part that is a function of the bundles alone is re-derived from
  the snapshot's bundles. A part that reads project facts outside the fold, RBS, the filesystem, an environment
  variable or a pre-pass result is **stored**; re-deriving it would recompute the old world from new inputs and the
  diff would be empty.
- **Every part names its validator** in a registry:

  | Validator | Meaning | Parts today |
  | --- | --- | --- |
  | `fold` | pure function of the bundles; re-derived and diffed | def, method, ancestry, mixin, layout and census tables; the literal constant table; header anchors (WD4) |
  | `carried` | stored in the snapshot, diffed entrywise | the parameter-inference table; the `pre_eval:` publication |
  | `identity` | rebuilt whole; a change is "everything" | the RBS environment, the plugin surface, the configuration, the synthesized source RBS |
  | `external` | a file input whose every change moves a fingerprint part or carried row | the dependency-source index, a supplied discovery seed |
  | `file_derived` | built for the analysed file inside its recording window | class-ivar and class-cvar tables, program-global tables, published-constant marks |
  | `file_local` | a function of the analysed file's parse | the syntactic members |

  An `external` part identified by name and version does not qualify when its files can change in place. A member
  may have both a `fold` and a `carried` part (the constant table joins the literal fold with the `pre_eval:`
  publication). A stored digest replaces a stored value only where the value is not kept: a plugin fact
  ([ADR-88](../adr/88-incremental-plugin-fact-soundness.md)), later a def summary.
- **Comparables.** Exact by default, order included; mixin lists and header nestings are ordered, and a member is a
  set only if the registry lists it unordered. A def slot compares its code fingerprint, its **parse context** (the
  file's parse-affecting magic comments), its recorded `Module.nesting`, its contest mark and, until WD9, its start
  line. A typed member compares its type by equality.

### WD4 — The per-file index and its footprint

**A file's per-file index is a function of its bytes and of the project-world rows in its footprint, and every
footprint row is filed.** The footprint is closed under three reads: (1) **key correspondence**, where an overlay
entry at K comes from the seed's entry at K and the file's walk, and the row is filed when typing reads it; (2) **the
file's anchor row**, a fold projection keyed by path naming the file's own declarations, read in place of
adjudicating headers against every class name, so an edit elsewhere that re-anchors them moves the row; (3)
**builder reads** through views. A step that needs anything else, such as every class name, reads a projection the
fold built for it.

### WD5 — A cache hit carries what its miss read

An engine cache hittable while a ledger capture is open is (1) **carrying**: one keyed `fetch(key) { compute }` is its
sole reader; a miss runs under a nested capture and stores the rows; a hit files them into every open capture; an
entry stored with no capture open is a miss under one; a cache with a nested slot or audit bypass is split first; (2)
**row-free**, with a static spec that its compute cannot reach a view read; or (3) **shut under capture**. This covers
Memo slots, memo fields and Frame-held memos, not plugin-held memos (WD6).

### WD6 — Plugin reads

An IO-boundary read files a row, so a capture sees it and a hit replays it. Plugin reads of engine facts go through
the views. A plugin typing hook that answers adds `surface(plugin_id)`. A stale plugin row costs `--incremental` a
full baseline (ADR-120 WD1). **Contract:** a plugin reads the project only through `Scope`, `Reflection`, the fact
store, the IO boundary and its producers' declared `watch:` globs; any other read, an environment variable included,
makes it opaque. A plugin's own index revalidates through IO-boundary rows, not a fingerprint it computes itself.

### WD7 — The language server's position-index cache

One entry per open document holds the parse, the scope index and its receipt, found by buffer-entry identity, built
and consulted inside the request scope, holding no digest run or resolver memo of its own. Tiers:

1. **Stat.** Every path the fold read matches its ADR-87 stat pack; environment and plugin surface are the same
   objects; configuration and effects identity have the same content; external rows are fresh. A moved or racy tuple
   re-hashes that file; strict validation hashes all. Pass: **hit**, no fold.
2. **World.** Bytes moved; fold and diff. No moved row: hit.
3. **Key.** The entry's rows tested against the moved rows.

Only tier 1 serves at first; tiers 2 and 3 wait for the edit battery to pass for the server's world. A hit answers
what an uncached request would answer now. The pack's instant is the request's start, so a write between digest and
pack is racy. Tier 1 extends ADR-87's coarse-tick exposure to every position request; until that is fixed where it
lives, the server validates strictly when every folded file's mtime is a whole second. Refreshed bundles replace the
context's. Later `type_of` calls append their external rows. Retention: latest buffer per open document, dropped on
close, capped by count.

### WD8 — The incremental closure

`closure = changed ∪ added ∪ readers_of(refine(moved))`, or the whole project when an identity moved (including the
synthesized source RBS, as today). A stale external row is a full baseline. `readers_of` is the session's inverted
index keyed on rows; a wildcard meets any moved row under its prefix. `refine` is ADR-89 WD2's cutoff and **compares
by equality**: the persisted summary is the type or a key shown injective, never a display string. Conversion is one
table family per PR, computed in shadow first, then flipped with its hand filings, name-keyed kinds and producer
deleted. **A kind is deleted only with the battery row that replaces it.** Unconverted families keep ADR-46's edges.

### WD9 — Positions

The def's start line stays in the def-slot comparable until a differential shows every cross-file position read is a
site row. A body cannot observe its own position through a type, and a spec pins that. A key holding an anonymous
class's name (which embeds its position) counts as positional until anonymous classes are named without one.

### WD10 — What stays out

A Frame missing from an in-run memo key (#2782; ADR-129's audit). Stat and validation races (#1561, #1586): the cache
adds no race class, though it widens where ADR-87's tier is trusted. Rows for RBS reads (#1544), a context-free return
summary, a live `type_of` memo, a persisted server cache, and reuse across buffer versions. The engine's own file
inputs are gated by a file-access spy, not converted site by site.

**Stop rule.** The conversion stops after the audit census, keeping ADR-46's edges, if a cold `--incremental` run with
rows on exceeds ADR-120 G3, if wildcard rows fire on most edits, or if a build step fails the footprint invariant
with no projection. WD5–WD7 and WD8's comparison rule stand either way.

### Invariants and their gates

| # | Invariant | Gate that can fail |
| --- | --- | --- |
| I1 | Every typing-time read of a converted member files a row | A spec over the view's public methods; a deny spec over raw access, `to_h`, `deconstruct_keys` and pattern matching; a reachability spec; fault injection; the scan-site list |
| I2 | The validator diffs exactly what the reader read | A property spec over a seeded edit battery; any fast path equals the full diff. Battery rows: extend fold, re-anchored compact header, swapped mixin order, magic-comment edit |
| I3 | Every world part's validator sees every change of its inputs | The registry spec fails on an unnamed part; each `carried` and `external` part edits **each input its builder read** in a new process and compares with `--no-cache` |
| I4 | A per-file index is a function of its bytes and filed footprint | Per build step, a per-file entry moves only if its project entry or the anchor row moved; a name-agreement spec against the fold |
| I5 | A bundle is a function of its file's bytes | [ADR-85](../adr/85-seed-bundles-and-lazy-def-node-handles.md)'s digest gate: perturbing B leaves A's bundle equal |
| I5b | A `fold` part is a function of the bundles alone | Re-derive under a changed signature file, symlink and environment variable: equal, or an identity moved |
| I6 | A hit leaves every open capture holding what its miss filed | Per carrying cache, a hit in a fresh capture yields a recompute's rows; a static reach spec; the `MemoAudit` job |
| I7 | No key holds a position unless declared positional | A blank line prepended moves positional rows only (after WD9) |
| I8 | A server hit equals an uncached request | A differential spec over edits and saves across two files; ADR-87 rows (same-size rewrite in the racy window, write between digest and pack, a formatter's second write, strict mode); a file-access spy; every field `reset_world` clears is in the world |
| I9 | A plugin read is a row, or the plugin is opaque | A return-memo hit after a plugin read is warm equal to cold |
| I10 | Cost | Allocations within 1% with recording off; cold `--incremental` within ADR-120 G3; a `bench/baseline.json` target |
| I11 | A cutoff's "equal" means equal | A property spec: unequal generated types never share a key; battery rows for a `Struct` option and a String encoding |

`--verify-incremental` never asks for the closure, so it cannot see a closure gap; the edit battery is the closure's
gate.

### Rejected alternatives

| Alternative | Reason |
| --- | --- |
| The ADR-129 journal as the persisted record | It empties with its capture, validates by identity and keys on nodes |
| A fifth `TypingState` kind for inputs | The ledger is already declared typing state |
| A `Scope` gateway as the primary recorder | Enforced by name; a table handed to a helper bypasses it. Kept as WD2's fallback |
| A view that is a `Hash` | Read in C without calling an override |
| A stored digest per read key for folded members | The persisted bundles already give the old value |
| Re-deriving the whole old world from the bundles | A part typed against the project outside the fold recomputes from new inputs; the diff is empty |
| A stored digest for a per-file derived table | Uncheckable without re-indexing the consumer |
| The changed set from the edited bundles' keys | Unsound under the finalize pass, on two shapes |
| "A per-file entry depends on the project entry at its key" alone | False for a file's own class names |
| Lazy layered views instead of the per-file merges | Seven rewrites where a perturbation spec per step suffices |
| The server's world tier from the first slice | It would serve an entry the server rebuilds today, on shapes the diff misses |
| A new racy-window rule for the server | The fix belongs in the stat tier, for every consumer |
| Plugin-held memos under WD5 | The engine cannot construct a plugin's instance variables |
| A key on the context generation | Unsound |

**Consequences.** A "wrong contributor" stale answer cannot be written for a converted family. A hub edit re-checks
only readers of moved rows. A whole-table reader costs precision until it has a projection. A plugin enumerating a
discovery table breaks loudly; none ships. The snapshot grows by carried parts and typed return summaries. The first
save of another file costs the server one rebuild, as without the cache.

**Relationship to other ADRs.** ADR-46 partially superseded family by family; ADR-84 WD2's capture and replay
generalise to WD5; ADR-85's bundles rebuild the `fold` parts; ADR-87's stat tier is WD7's tier 1; ADR-88's fact digest
validates `surface` rows; ADR-89 WD2 compares by equality and WD1's line leaves under WD9;
[ADR-116](../adr/116-hot-file-restructuring.md)'s keyed readers stay and gain a validator attribute; ADR-120 is
unchanged; ADR-124 gains the cache; [ADR-129](../adr/129-type-of-result-memo.md)'s closure gates guard the fourth
premise.

## Slices

One PR per slice. "Neutral" means no diagnostic or inferred type changes. S0 is PR #3530.

**Fix track.** Four stale answers on master. None waits for a measurement, and each is written in the form the
mechanism keeps. All four are proposed for v0.5.0.

| Slice | What lands | Gate | Closes |
| --- | --- | --- | --- |
| **F1** | ADR-89 WD2 persists the return type (or an injective key) and compares by equality; some cutoffs stop firing | I11; `wd2_structkw`, `wd2_enc` warm equal to cold; snapshot size reported | #3536 |
| **F2** | The `pre_eval:` publication is carried and diffed entrywise; a moved entry re-checks its readers, or the project where no reader edge exists | `pre_eval_typed` warm equal to cold in a new process; first rows of I3 | #3535 |
| **F3** | The def fingerprint gains the file's parse context | `magic_enc`, plus `frozen_string_literal`, `shareable_constant_value`, and a constant literal no def slice covers | #3537 |
| **F4** | The fold publishes header anchors; the per-file build reads them; a file whose anchors moved is re-analysed with its dependents. Also corrects a cold answer (`self` in a re-anchored compact class) | `compact` warm equal to cold; I4's name-agreement spec | #3538 |

**Mechanism track.**

| Slice | What lands | Depends on | Gate | Closes | v0.5.0 |
| --- | --- | --- | --- | --- | --- |
| **S1** | WD7 tier 1 only, coarse receipt, in #3530's request scope; shared by hover, inlay, signature help, completion. Neutral; latency | S0 | Indexer runs once on a repeated request (spy); I8; #3530's release pin; O8. The inlay default goes to the approval queue and waits on `workspace/inlayHint/refresh`, which the server does not send yet [V] | #3493's cache half; #2457's measurement | Yes |
| **S2** | The view in logging mode as audit barrier (I1); the validator registry (I3); footprint (I4) and purity (I5b) harnesses; a census note. Neutral | none | Answers equal with the barrier on and off; a removed filing is reported | The inventory #1538 is blocked on | Yes |
| **S3** | IO-boundary rows enter the ledger and the return memo's read set; `surface(plugin_id)`; WD6's contract | none | I9; ADR-84 WD2's recording-equivalence spec | #3200 | Yes |
| **S4** | WD5's carrying cache: the return memo, then each cache the census names; nested slots split first | S2, O5 | I6 for every hit order; cold `--incremental` allocation A/B | #1654 | Yes |
| **S5a** | Views over the def-slot family; rows beside edges; `World#moved` on disk with stored non-fold parts; row closure in shadow beside `gated_closure`. Neutral | S2, S4, F1–F4, gate G-A (F4, O1, O3, O4, O6, O12, O15) | I1, I2, I4; battery warm equal to cold with the red team's fixtures; O2, O13 | None | If G-A passes |
| **S5b** | The flip: closure from rows; hand filings, `symbol_fingerprints`, `appeared_symbols`, `method:` and `toplevel:` kinds deleted, each with its battery row | S5a | #3181's three rows; the battery; ADR-120 G3 on `engine-warm` | #3181; def-node half of #1634; #3442 [I]; retires F3's and F4's patches [I] | Conditional on the stop rule; else v0.6 |
| **S6a** | Methods, visibilities, envelopes, marks, with scan projections | S5b | As S5; the hub row (O14) | #1538, #1634, #2092 | No |
| **S6b** | Classes, superclasses, mixins, compared in order | S6a | Extend-fold fixture; `mixin_order` | #2930; #2100 [I] | No |
| **S6c** | Constants and typed tables; the ivar-write projection split (pure regrouping into the fold, RBS- and filesystem-reading resolution stays a carrying cache) | S6b, O15 | As S5; F2's diff becomes the carried part | #3188 re-examined | No |
| **S6d** | Censuses and refinements; the declaration signature and `sources` retire | S6c | `refine_first` passes before the `refinement:` kinds go | ADR-46 and ADR-89 WD1 supersession marks | No |
| **S7** | WD9: the def line leaves the comparable | S5b, O9 | I7 with the anonymous-class rule; ADR-88 WD3's line-shift spec | ADR-89's deferred line-shift split | No |
| **S8** | File-access spy over a baseline run; recorded readers for what it flags, `File.realpath` included | O16 | Every opened path is a carried row, an analysed-file digest, or an allow-list entry | #3481; the `path:` gem if O16 reproduces | Optional |
| **S9** | Server tiers 2 and 3 | S5a, O7 | S1's battery under the diff with the magic-comment, annotation, compact-header and `pre_eval:` shapes | None | No |
| **S10** | Per-entry plugin fact rows (ADR-88 WD5); producer caches as carrying caches | S6 | One each | #1565 | No |

F1–F4, S1, S2 and S3 can start together. The v0.5.0 commitment is F1–F4 and S1–S4. S5a moved out to v0.5.x
(#3552, ratified decision 12); S5b is the deciding slice. The wave cut is in the [horizon note](20261202-v050-design-horizon.md). No
slice closes #1586 or #1561; they stay with ADR-87.

## Check against the horizon constraints

The two horizon consults (see the [horizon note](20261202-v050-design-horizon.md)) set shape constraints on the
recorder. Against the Opus horizon's R1–R6: one recording substrate holds in substance (the ledger is declared typing
state, not the journal array, which that consult conceded in cross-critique); symbolic keys hold except that an
anonymous class's name embeds a position (`lib/rigor/inference/anonymous_meta_class.rb:61-71` [V]), which WD9 treats
as positional; lazily digestible records hold, realised as "re-derive `fold` parts, store the rest"; one schema, plugin
opacity and #3493 as the first consumer all hold. Against the Fable horizon's items 1–7: "no cache keeps its own
validity list" holds with two hand-written lists to watch (the world's identities and the validator registry), and
the issue #3535 showed an entry can be wrong while present, which is why I3 edits inputs instead of checking names;
the entry form deviates (absence, wildcards, positional members, emptiness and presence rows instead of
kinds); recording cost is open (O1, O2); the rest hold.

Ordering: both horizons put ADR-116 WD2 (#1194) before the recorded reader. This deviates: #1194 has no accepted
interface, so the registry attaches to `MEMBER_CLASSES` (`discovery_index.rb:121` [V]); that table calls mixin lists
`set_valued`, so the comparable is its own registry attribute. The horizons place edge digests at v0.7 and a single
reuse source at v0.8; S5 brings the def-slot family forward, and if G-A fails the conversion returns to their
schedule. The recorded reader is compatible with the cross-def half of the
[mutable-value work](20261202-v050-design-mut.md): a callee summary read is a `summary` row (see also the
[callee-summary note](20261202-v050-design-callee-summary.md)).

## Measurements before ratification

In order: O6 (it needs no production code and has already found one defect), O15, O3, O5, O4, candidate keys against
the full diff per member (still unmeasured for the ivar projection), O12, O1 (ratify WD2 only after it), O8 in S1's
PR, O16 and O17, then O2/O13 and the closure-size table for S5b, O14 for S6a, O9 for S7, O7 for S9. WD5, WD6, WD7 and
WD8's comparison rule could be ratified now; F1–F4 need no ratification since each fixes a filed defect. The first
eight items decide WD2, WD3's registry and WD4.

## Risks, and what would make this wrong

- **More channels than the red team found** [I]: a value cached into a per-file type, a table copied into a plugin
  service, a lazily read file. The defence is I3's input edits, I5b, the spy and the battery, which is only as wide as
  the shapes someone wrote.
- **The footprint invariant constrains unlisted code.** A fourth read added to a build step is caught only by the
  perturbation edit set and the missing `keys`. Until #1194 lands, the list is a spec's allow-list.
- **Scans and reader-side projections may dominate.** The ivar-write table cannot move into the fold whole. If the
  census finds many like it, the stop rule fires.
- **F1 may cost reuse or size.** If a digest replaces typed summaries for size, I11's property spec is all that stands
  between the design and #3536.
- **F4 changes a cold answer** on correct programs, in the direction Ruby resolves the constant; it needs a corpus diff.
- **The whole-second rule is a heuristic.** An archive-unpacked project on a fine-grained filesystem pays a hash of
  every file per request (about 30 ms at 1,293 files [P]), the safe direction; a coarse mount with fractional mtimes
  is not caught until #1586 is fixed.
- **The uncached reference has its own staleness.** The file list is fixed per generation
  (`project_context.rb:319-320` [V]), so a new file is invisible to both; a stale plugin index (O17) is stale in both.
- **The battery is the closure's only gate** (`docs/adr/89-semantic-propagation-gates.md:165` [V]).
- **ADR-120's flip may not be wanted soon.** Then F1–F4 with S1–S4 is the whole recommendation.
- **The synthesis's own record.** The first draft stated an invariant a two-file fixture falsified after a 240-pair
  probe passed it. Every [I] deserves the same suspicion: #3442 closing with S5b, the anchors being pure, adopting
  refreshed bundles being sound, and the child-view cache fitting O1's bound.
- **What would make the design wrong:** a census finding reads the recorder catches and the views miss, or O6 runs
  that keep finding parts no registry entry describes. Either says the world is not enumerable from the tables, and
  v0.5.0 would stop at S4.

## Appendix: red team

The red team (Opus 5.5) attacked the first draft with two-version fixtures: prime a snapshot on `v1` with
`rigor check --incremental --workers=0`, copy `v2` over it and run `--incremental` (warm), run `--no-cache` on a fresh
copy (cold), and diff. Types were printed with `Rigor::Testing.dump_type`, so drift shows even where no rule fires.
"Under the design" is a reading, marked [I]; "on master" is a run. Severity: **H** a silent persistent stale answer
on a common shape or a wrong clause; **M** a stale answer on a rare shape or a design-introduced hole on a common one;
**L** latent, known, or wording.

| # | Attack | Why it was missed | On master | Sev | Disposition |
| --- | --- | --- | --- | --- | --- |
| A1 | `Struct.new(:x)` gains `keyword_init: true`; cold `Dynamic[top]`, warm `Struct(x: 1)` | The cutoff compares `describe(:short)` (`runner.rb:881`, `:1026`); `StructClass#describe` drops `keyword_init` (`type/struct_class.rb:47`, `:63`) | Yes [R] | M | Folded in: compare by equality (WD8, I11, F1) |
| A2 | `"\xFF"` becomes `"\xFF".b`; warm keeps "always falsey" on `valid_encoding?`, a wrong diagnostic | `Constant#describe` is `value.inspect` (`type/constant.rb:67`) | Yes [R] | M | As A1 |
| A3 | A factory switches between two `Class.new do … end` classes | `AnonymousClassName.display` drops its position key (`type/anonymous_class_name.rb:36-40`); `App#describe` omits `bound` (`type/app.rb:52`, `:79`) | Latent [R] | L | As A1; a property-spec case (I11) |
| A4 | `LIMIT = Builder.limit` in a `pre_eval:` file; `Builder.limit` starts returning `"10"`; cold `String`, warm `Integer` | The publication is typed against the project seed (`pre_eval_constants.rb:102`, `:135`), but the draft called it `external`; re-deriving the old world recomputes it with the new `Builder` | Yes [R] | H | Folded in and generalised: only pure folds re-derived; the publication is carried; O6 edits each input (WD3, I3, I5b, F2) |
| A5 | `# encoding: utf-8` becomes `binary` on line 1; no line moves | The comment is outside every def slice but `DefNodeResolver` re-parses the file; the draft's server tier 2 would have introduced it to the server | Yes [R]; server via tier 2 [I] | M | Folded in: parse context in the def comparable; world tier left S1 (WD3, WD7, F3) |
| A6 | `wrap.rb` gains `class Outer` in `module Wrap`; `leaf.rb` has `class Outer::Leaf`; cold `Dynamic[top]`, warm `2` | Entries keyed `Outer::Leaf` move from an edit to a file that never names it; per-file adjudication (`scope_indexer.rb:158`) disagrees with the fold (`:6964-6971`) | Yes [R] | M | Folded in: footprint invariant, anchor row, name-agreement gate (WD4, I4, F4) |
| A7 | `module M` gains `refine String`; another file uses it | `refined.rb:56`, `scope_reads.rb:162` and `published_constant_ivars.rb` short-circuit on `empty?`, which the draft's view did not list; master survives through a name-keyed edge S6d deletes | No [R]; at S6d [I] | M | Folded in: `empty?` files `(member, EMPTY)`; kinds deleted only with battery rows (WD1, WD2, WD8, S6d) |
| A8 | `include M1; include M2` swapped | The draft compared "set-valued" members as sets; mixin order picks the winner | No [R]; at S6b [I] | M | Folded in: exact comparison by default (WD3, I2, S6b) |
| A9 | A formatter's second write lands between digest and stat pack | Outside a digest run the pack's instant is taken at pack time (`file_digest.rb:97-100`, `:173-175`); keeping a run alive memoises `validation_stat` (`:166-171`) | No; S1 is new [RC] | M | Folded in; closed in code by #3530 (WD7, I8, S1) |
| A10 | Coarse-timestamp mounts (HFS+, FAT/exFAT, some NFS, SMB, 9p) | The racy rule compares a filesystem-granular mtime with a `CLOCK_REALTIME` instant (`file_digest.rb:199`); #1586's class | Yes, known [RC] | L | Partly folded in (stated; strict on whole-second mtimes); a new racy reference rejected here (WD7, WD10) |
| A11 | An `rbs_inline` annotation changes a return type | No validator named the synthesized source RBS; master survives via `source_rbs_gate.moved?` (`incremental_session.rb:400`) | No [R] | L | Folded in as an `identity` part (WD3, WD8) |
| A12 | A `path:`/`git:` gem under `dependencies.source_inference` edited in place | Walked gems are keyed `[name, version, mode]` (`gem_resolver.rb:59-64`, `incremental_snapshot.rb:422-428`) | Yes [RC, I]; not run | M | Needs O16; the registry rule is folded in (WD3, S8) |
| A13a | Producer `watch:` globs | Ten shipped plugins `Dir.glob` inside `watch:`ed producers, opaque by the draft's letter | Wording | L | Folded in as a recorded channel (WD6) |
| A13b | Plugin-held memos (`plugins/rigor-actionpack/lib/rigor/plugin/actionpack.rb:349-375`) | Revalidated by size plus mtime, no ctime, inode or racy rule (`render_locals.rb:148-157`) | Server [RC]; not run | L | Scope folded in; construction rejected; needs O17 |
| A14 | ENV | No engine ENV read reaches typing (`RIGOR_PLUGIN_ISOLATION` picks the inflector, `plugin/isolation.rb:122-130`); plugins and the `pre_eval:` walk may read ENV unrecorded | n/a | L | Folded in: opaque read; fourth premise |
| A15a | `ivar_contributions.rb:60`: memo shape | A nested memo in `slot[2]` (`:157-168`) and a `MemoAudit.suspended?` bypass (`:253`) | Code [RC] | M | Folded in: convert only one keyed `fetch` (WD5, O5) |
| A15b | The same memo: fold purity | It reads RBS (`:181-188`) and `File.realpath` (`:244-248`); in the fold, a re-derived old world would move with them | Code [RC] | M | Folded in as I5b; split needs O15 (S6c) |
| A16 | Anonymous class keys embed `path:line:col` (`anonymous_meta_class.rb:61-71`) | The shift spec fails on any file with an anonymous class | Conservative [RC] | L | Exemption folded in; re-keying rejected as unit-identity work (WD9, I7) |

Controls that held on master: a transitive `include` added to a module; a same-size rewrite with the old mtime
restored (ctime still moves on APFS); a cross-file mixin case; the example `rigor-routes` plugin, where editing
`config/routes.yml` triggers a full analysis; `.rigor.yml` `paths:` and `pre_eval:` glob changes, digested via
`configuration.to_h` (`configuration.rb:202`, `:293`); and `__FILE__`, `__LINE__`, `__dir__`, which do not fold to
constants, so WD9's spec pin is load-bearing. A side finding outside the design:
the red team reported that `Class.new(String) do def foo = 1 end.new.foo` draws `undefined method 'foo' for String`
on correct code. It did not reproduce on master `f3caad620` (no diagnostics), and #2847, which tracks the shape,
gives none there either, so #2847 may already be fixed.

Issues filed from the red team:

| Issue | Title | Rows | Slice |
| --- | --- | --- | --- |
| #3535 | Incremental keeps a stale type for a pre_eval: constant typed through a project method | A4 | F2 |
| #3536 | Incremental WD2 comparison keys types by describe(:short), so distinct types keep a stale answer | A1, A2, A3 | F1 |
| #3537 | Changing only a magic encoding comment is not seen by warm incremental | A5 | F3 |
| #3538 | Warm incremental misses a reader when another file re-anchors a compact class header | A6 | F4 |

A12 and A13b were read from code, not reproduced, and were filed afterwards as #3579 and #3580; O16 and O17 decide them.
