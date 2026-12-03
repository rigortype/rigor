# The site reader is passed to `method_definers` as `sites:`, and the block and tail definers are read beside it

- **PR:** [#3647](https://github.com/rigortype/rigor/pull/3647)
- **Issue:** [#3562](https://github.com/rigortype/rigor/issues/3562)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-04

## Background

ADR-119's amendment (A6) says `closed?` is computed in `Reflection.method_definers`, "the only place that holds
both layers", and that it answers "the candidates as `SymbolId`s and sites". Slice S0 gave it the signature
`method_definers(class_name, method_name, kind:, scope:)`, which has no way to reach the bundles. The issue does
not say how the site layer arrives, or where the block definitions and the top-level `def`s that F3 of #3595's
review asks for are reported.

## Options and trade-offs

- **New members on `MethodDefiners`** (`block_targets`, `unattributed`, `tail_targets`). One value holds
  everything. Each new `Data` member needs a `sig/` row that sig-gen cannot type, so three more
  `# sig-gen gap: #1150` markers; a lane may not add a marker without authorisation.
- **An optional `sites:` keyword, and readers beside the value.** `method_definers(…, sites:)` computes
  `closed?` from both layers and keeps its three members. `DefinitionSites#block_definers(class_name, name,
  scope:)` and `#ownerless(name)` answer the block definitions and the unattributed sites;
  `Reflection.implicit_tail_definers(name, scope:)` answers the top-level and `Object` / `Kernel` definers. No
  marker; a reader that lists makes three calls instead of one.
- **A second entry point** (`method_definers_with_sites`). Two functions that must agree on `known?`.

Three more points of the same kind:

- `Protection::DiscoverySeed::Fold` gains `renames` (the compact-header renames the fold applied), as the design
  record's `Fold(tables, bundles, renames)` has it, so a key of the folded tables can be found in each file's
  rows.
- `ProjectContext#fold_view_for(path:, bytes:)` answers `FoldView(scope, fold)`, and `#seeded_scope_for` and
  `#discovery_seed_for` are now its `scope` and its fold's `tables`. One fold serves the scope and the bundles.
- The member-reader condition ("the slot is neither possible nor contested") is asked of the fold's discovery
  index through one new keyed reader, `Scope::DiscoveryIndex#uncertain_def_slot?(class_name, method_name, kind)`
  (`possible_method?` for the side, or a contested def-node slot), over `Fold#discovery`. The alternative was to
  read each bundle's `possible_*` and `contested_*` sibling tables directly, which would have made the site
  reader the first file outside the table owners to read a sibling, against ADR-119 WD1.
- `DefinitionSites#header_sites` also answers the constant write that creates a class (`K = Class.new`,
  `S = Struct.new(:a)`), mechanism `:constant_write`, because the bundle lists such a file as a declarer and the
  contributor rule would otherwise refuse every such class. Value constants stay out.

## Decision

The second option. `method_definers` without `sites:` answers exactly what S0 answered, so no existing caller
changes, and `closed?` with `sites:` is still computed in `method_definers`. The cost is that the block and tail
definers are separate calls; if the maintainer prefers them as members, the change is the three `sig/` rows and
moving two functions.

## To undo

Move `DefinitionSites#block_definers` and `Reflection.implicit_tail_definers` into `MethodDefiners` members
(with their `sig/rigor/reflection.rbs` rows and markers), and update `docs/internal-spec/reflection.md` and the
drift pin in `spec/rigor/public_api_drift_spec.rb`. Nothing in `lib/` calls either yet; the definition provider
(#3563) and the references ledger (#3567) will.
