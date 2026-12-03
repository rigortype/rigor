# The read audit's logging-mode view answers every message its table answers, and the validator registry sits beside MEMBER_CLASSES with rows ADR-134's table does not spell out

- **PR:** [#3626](https://github.com/rigortype/rigor/pull/3626)
- **Issue:** [#3551](https://github.com/rigortype/rigor/issues/3551)
- **Class:** open-choice
- **Precedent:** [ADR-134](../docs/adr/134-read-ledger.md)
- **Decided:** 2026-12-03

## Background

Slice 134-S2 lands ADR-134's recording view "in logging mode", the validator registry, and a census.
The ADR describes the sealed view (WD2) and gives the registry as a table of validators and example
parts (WD3); both are deferred behind gate G-A, and the issue says only that the slice "records; it
seals nothing" and "changes no answer". Seven things had to be settled to write it. None changes an
answer or a default run: the audit is off unless `RIGOR_READ_AUDIT=1`, and the allocation A/B with it
off measured +2,225 objects in 85.8M (+0.00%).

## Options and trade-offs

1. **What a logging-mode view does with a message outside its pinned surface.** A sealed view has no
   `each`, `keys` or `merge` and fails loudly. In logging mode that would stop the run at the first
   reader that enumerates a table, and the gate asks for equal answers. The view therefore answers
   the message from its table and files it as a whole-table read under the message's name and the
   reader's site; it also answers class tests (`is_a?(Hash)`, `nil?`, `frozen?`) from the table
   without a row. The cost is that the audit cannot prove a reader would survive sealing; what it
   buys is the list of readers to convert (62 scan sites on Rigor's `lib`).
2. **A table handed to a consumer that takes only a real `Set`.**
   `ScopeIndexer::ProgramGlobals.union_write_census` passes the global-write census to `Set#subset?`,
   a C-level type check no view can answer. Options: rewrite that reader as point reads (a conversion,
   which is slice S5a's work and touches the default path), or give the member no view and file each
   read of it as a whole-table read. The second keeps the engine untouched and over-approximates the
   member's reads.
3. **Registry rows the ADR's table does not name.** The table lists six validators and example
   parts. Covering every `DiscoveryIndex` member needed: `run_state` for `run_generation` (the run's
   token is no part of the world, and filing it under `identity` would make every run "everything
   moved"); the constant-write projections (`constant_sources`, `constant_writers`,
   `constant_shadowers`, `published_constant_names`) under the literal-constant fold; the
   `possible_*` / `contested_*` siblings with their members; `discovered_refinements` as a fold with
   an `external` half (the walked gems); `published_constant_alias_names` with the file-derived
   marks. `discovery_seed` is `external` with no input listed, since no snapshot is written under one.
   `dependency_source_index` is filed `external` as WD3's table has it, though WD3 also says a part
   identified by a name and a version "does not qualify as `external` when its files can change in
   place", and a `path:` gem does: its `gem_file_in_place` input is listed `stale: 3579`, and its
   example pins the stale answer a warm run keeps. The other reading files the part under `identity`
   (or splits the `path:` gems out) now; that decides how #3579 is fixed, which is not this slice's.
4. **What "an edge covers a row" means.** ADR-46 edges name files and names, rows name entries, and
   no document maps one to the other. The report calls a row covered by path when the reader holds
   an edge to every other contributing file, and by name when a name-keyed edge's name is the row's
   key, last segment, inner key or `key#inner`, without comparing the edge's kind. A per-kind table
   of which edge fires for which entry would be exact, and would restate the hundred hand filings
   the ledger exists to replace. The lenient match under-counts uncovered rows and is labelled so,
   in the census header too. A row every folded file contributes to (the parameter envelopes hold one
   under a marker key) explains no edge, for the reason a whole-table read explains none.
5. **Where the audit loads.** `lib/rigor/scope.rb` requires `read_audit.rb` beside `memo_audit.rb`,
   and the file reads `RIGOR_READ_AUDIT` once at load, as `MemoAudit` reads its switch. The
   alternative, a conditional `require` behind the environment variable, keeps three small files off
   a default run's load and puts an environment read in a hot file.

6. **Where the registry and the bundle fold live.** The first draft put the registry in its own file
   and folded bundles in `ReadAudit::FoldWorld`. `spec/rigor/declaration_facts/admission_census_spec.rb`
   counts a member's name wherever a file outside the table owners spells it, so the registry read as
   a copy of every table (a row under every member, with a `justified:` classification owed for the four contested
   members), `FoldWorld` as a raw read of a bundle's `classes` slot, and the hand-off list as a copy of
   the census. Recording those is a gate row with no precedent for a file that names members without
   reading a table. The other reading is that both belong to the owners: the registry is an attribute
   of the member declarations, which the issue places at `MEMBER_CLASSES` in
   `lib/rigor/scope/discovery_index.rb`, and a fold of bundles is fold code, which ADR-134 WD2 keeps in
   the fold's files.
7. **Signature rows the provenance gate calls residue.** `rigor sig-gen` proposes accessor and
   constructor rows for the four new `Data.define` classes, and
   `spec/rigor/sig_gen/provenance_spec.rb` counts each as hand-authored residue (30 rows over two
   files pinned at 0). Clearing them needs a `# sig-gen gap:` marker or a moved pin. Leaving the rows
   out costs nothing the ratchet reads: its own delta stays under zero without them.

## Decision

Each point takes the first-described reading: the logging view answers and files; the census member
is listed in `WorldRegistry::RAW_HANDOFFS` with its consumer; the registry carries the rows above, with
`run_state` as a seventh validator that means "not part of the world"; coverage is the path rule
with the lenient name match; the audit loads with `Scope` and installs its hooks only when enabled; the registry is
`DiscoveryIndex::WorldRegistry` in `discovery_index.rb` and the fold is
`ScopeIndexer.fold_seed_bundles`, so the admission census is unchanged; the `Data` rows are not
declared, so no provenance pin moves and no marker is added.
ADR-134 fits closely for points 1 and 3 (its WD2 says "the same class in logging mode is the audit
barrier", and WD3 says the registry "also covers what is not a discovery member"), and gives no
wording for points 2, 4 and 5, which follow `MemoAudit`'s shape (ADR-127, ADR-129): a switch read at
load, off by default, that observes and never decides.

## To undo

Nothing in a default run depends on any of it. Sealing a member (S5a) removes its `method_missing`
path and its `RAW_HANDOFFS` entry by converting the reader. A registry row can be re-filed under
another validator in `lib/rigor/scope/discovery_index.rb`;
`spec/rigor/scope/discovery_index/world_registry_spec.rb`
pins the two-part members and the `run_state` row. A stricter coverage rule changes
`ReadAudit::Report#named?` and the counts in the census note of the PR, and no gate reads those
counts. Moving the load behind the environment variable is one line in `scope.rb`.
