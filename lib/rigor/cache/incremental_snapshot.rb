# frozen_string_literal: true

require "fileutils"
require "digest"
require "zlib"
require "prism"

require_relative "engine_source"
require_relative "store"
require_relative "rbs_descriptor"
require_relative "../analysis/shadow_harness"
require_relative "../analysis/run_cache_key"
require_relative "../analysis/runner/run_level_facts"
require_relative "../environment"
require_relative "../analysis/path_expansion"
require_relative "../rooted_glob"

module Rigor
  module Cache
    # ADR-46 — disk persistence for the incremental analyzer's per-file state, so a `--incremental` session
    # survives across processes (one `rigor check` invocation reads the prior run's per-file diagnostics +
    # dependency graph, re-analyzes only the changed closure, and serves the rest from disk).
    #
    # Unlike ADR-45's whole-run cache (record-and-validate ONE entry, invalidated by any analyzed-file change),
    # this snapshot is loaded UNCONDITIONALLY when the global fingerprint matches — the per-file digests
    # *inside* it drive the incremental re-analysis decision; they do not gate the load. The fingerprint
    # captures the inputs whose change requires a full rebuild — the resolved configuration, the RBS
    # environment, the engine version and (on a checkout) the engine's own source — but NOT the analyzed
    # source contents. A fingerprint mismatch (config / gem / version / engine change) drops the snapshot and
    # forces a full re-analysis, the conservative direction.
    #
    # An engine change drops the WHOLE snapshot rather than part of it, which is a soundness point before it
    # is a simplicity one: every section here except `digests` is a value the analyzer computed, so a changed
    # engine can move any of it — including the dependency edges, where a new engine recording an edge the old
    # one missed would let a recheck skip the very file that needed re-analysing. Retaining the one
    # engine-independent section would not pay either: `digests` is 2.5% of a 2.5 MB snapshot of this repo,
    # and re-deriving it is a file-digest walk costing ~0.2% of the full run it would be saving.
    #
    # Every operation is fault-tolerant: a missing, unreadable, schema-mismatched, fingerprint-mismatched, or
    # corrupt snapshot loads as nil (→ a cold full run), and a write failure is swallowed (→ the next run is
    # cold). A cache must never break a run (the ADR-45 invariant).
    class IncrementalSnapshot
      # Bump when the on-disk shape changes so stale snapshots are ignored rather than mis-deserialized. 5:
      # the blob is zlib-deflated (ADR-54 WD2 parity with `Store` entries — the snapshot is the one cache
      # artefact that does not go through `Store`); a raw pre-5 blob fails the inflate and loads as nil, the
      # usual fault-tolerant cold-run path. 6: adds the ADR-85 WD2 `seed_bundles` section (per-file discovery
      # contributions with `(node_id, name, fingerprint)` def-node handles); a pre-6 blob mismatches the
      # SCHEMA gate and loads as nil (a clean cold rebuild — no migration). 7: the seed bundle gains a
      # `singleton_def_sources` table (ADR-46 slice 4 extended to class/singleton methods) AND `digests`
      # switches to ADR-87 packed stat entries; a pre-7 blob mismatches the gate and loads as nil (clean cold
      # rebuild). 8: each seed bundle additionally gains a comment-stripped `code_fingerprint` for the B1
      # bundle-equality gate; a pre-8 blob mismatches and loads as nil (clean cold rebuild). 9: adds the ADR-88
      # WD1 `plugin_fact_digest` (a fingerprint of the plugin fact SURFACE — ADR-9 facts, ADR-60 producer
      # values, and `incremental_state_fingerprint` hooks — that a cached diagnostic can depend on but the
      # global fingerprint does not capture); a pre-9 blob mismatches the SCHEMA gate and loads as nil (a clean
      # cold rebuild — no migration). 10: ADR-89 WD1 adds a per-file `declaration_signature` to each seed
      # bundle (the per-def parameter-shape / visibility / ancestry surface the declaration-stability gate
      # compares) and WD2 adds `return_summaries` (per-def observed-key return descriptors + mutation-effect
      # sets the behavioural-stability gate compares); a pre-10 blob mismatches the SCHEMA gate and loads as
      # nil (a clean cold rebuild — no migration). 11: ADR-67 WD6c lift adds `param_table` (the inferred-param
      # seed table the run's diagnostics were computed under, diffed on the next recheck to invalidate a
      # callee whose seeds moved because a caller changed); a pre-11 blob mismatches the SCHEMA gate and
      # loads as nil (a clean cold rebuild — no migration). 12: ADR-103 WD13 / issue #382 adds the effects
      # sidecar — `effect_collections` (the per-file {Rigor::Effects::FileCollection}s a collecting run
      # produced) and the `effects_identity` they were produced under; a pre-12 blob mismatches the SCHEMA
      # gate and loads as nil (a clean cold rebuild — no migration). 13: issue #644 adds `constant_decls`
      # (the per-file constant PUBLICATION CENSUS — `{qualified name => [literal] | :unpublishable}` — whose
      # diff drives the new `constant:` edge's producer) and grows each seed bundle's row grammar by its own
      # `constant_writes` census; a pre-13 blob mismatches the SCHEMA gate and loads as nil (a clean cold
      # rebuild — no migration). 14: issue #707 widens each seed-bundle def row from `[node_id, name,
      # fingerprint]` to `[node_id, name, fingerprint, nesting]`, carrying issue #681's recorded
      # `Module.nesting` so a bundle-served callee resolves its constants under the declaration that owns it
      # instead of a peel of the receiver's name; a pre-14 blob mismatches the SCHEMA gate and loads as nil (a
      # clean cold rebuild — no migration). The bump is what keeps a pre-14 blob REJECTED rather than MISREAD:
      # a three-element row destructures with `nesting` nil, which is indistinguishable from a top-level def,
      # so every unchanged file would silently keep the pre-fix peel. 15: issue #682 gives each seed bundle a
      # `header_nestings` table — the `Module.nesting` each class / module DECLARATION HEADER is written in —
      # so a bundle-served class resolves its superclass and include names in the cref Ruby resolves them in
      # rather than by peeling its own qualified name; a pre-15 blob mismatches the SCHEMA gate and loads as
      # nil (a clean cold rebuild — no migration). Absence here is gradual rather than misread (the resolver
      # falls back to the peel), but a warm run that peels where a cold run does not is exactly the
      # `--verify-incremental` divergence 14 was bumped for.
      # 16: issue #722 residue 1 gives each seed bundle's `superclasses` values a ROOTED MARKER — a leading
      # `::` on an ancestor name the site wrote rooted (`class X < ::Base`, `Class.new(::Parent)`) — so the
      # resolvers anchor it at the top level instead of walking the enclosing nesting. The value stays a
      # String, so a pre-16 blob deserialises cleanly and is exactly why the gate has to reject it: an
      # un-rooted value is indistinguishable from "not rooted", and every unchanged file would keep the
      # pre-fix answer on a warm run while a cold run gave the right one.
      # 17: issue #716 changes what a seed-bundle def row's `nesting` MEANS without changing its shape. A
      # top-level def now records the EMPTY chain (Ruby's `Module.nesting` there is `[]`), so the resolver
      # anchors its constants at the top level instead of peeling the caller's namespace; `nil` narrows to
      # "no chain recorded at all". A pre-17 blob stored `nil` for exactly the top-level defs that now store
      # `[]`, deserialises cleanly, and would send every unchanged file's top-level helper back to the peel
      # on a warm run while a cold run resolved at the top level — the `--verify-incremental` divergence 14
      # was bumped for, in the same table.
      # 18: issue #728 re-keys each seed bundle's `header_nestings` VALUE from one chain per class to one
      # chain per ancestor NAME the class's sites wrote, plus an unkeyed chain holding the old union. A
      # pre-18 blob's Array value is not a Hash and the resolver's per-name lookup would raise on it, so the
      # gate has to reject it — and even a reader that tolerated the old shape would serve the per-class
      # union for every unchanged file, which is the answer this issue exists to stop giving.
      # 19: issue #668 re-keys a constant write through a base no name reaches — `k::LIMIT = 7` — from the
      # bare last segment to the wildcard `*::LIMIT`, in `constant_decls` and in each seed bundle's
      # `constant_writes` census alike. A pre-19 blob's `LIMIT` key deserialises cleanly and reads as an
      # ordinary top-level write, so every unchanged file would keep publishing the `Foo::LIMIT` the write
      # may already have replaced while a cold run made it gradual — the `--verify-incremental` divergence
      # 14 was bumped for.
      # 20: issue #722 residue 2 adds each seed bundle's compact-header re-anchor census, without which a
      # warm fold sees no candidate for an unchanged file and keeps serving the pre-fix `Wrap::Outer::Leaf`
      # for a `class Outer::Leaf` that reopens `::Outer::Leaf`.
      # 21: issue #915 widens the seed bundle's `extends` table to a singleton-body `include` / `prepend`;
      # a pre-21 bundle for an unchanged file would keep the narrower record and still report the
      # `case Widget when M` arm unreachable.
      # 22: issues #796 / #794 add `run_level_rows` — the cold run's `definition-build-failed` set and its
      # HKT-scan outcome, the two rows a narrowed run cannot re-derive from the files it analyses. A pre-22
      # blob has no such section and would deserialise it as nil, which reads as "nothing cached" and is
      # therefore not misread — but a snapshot written by an engine that did not yet REPLAY them was also
      # written by one whose narrowed runs under-reported, so the gate rejects it and the next run is cold.
      # 23: issue #992 gives each seed bundle a `parameter_envelopes` table — the joined positional envelope
      # of every method a file records, plus its module / dynamic-surface marks — which `call.wrong-arity`
      # reads for a method no signature declares. A pre-23 bundle folds as "no envelopes", which only ever
      # withholds a check, but a warm run that withholds where a cold run fires is still the
      # `--verify-incremental` divergence 14 was bumped for.
      # 24: issue #1097 gives each seed bundle a `deferred_ranges` table — the per-file def / block /
      # lambda body ranges `Scope#*_def_shadows_call?` orders a project-defined `sig` override
      # against. A pre-24 bundle would fold as "no ranges", which the predicate reads as "cannot
      # order → shadow" — a warm run declining the binding where a cold run binds.
      # 25: issue #1097 extends each `deferred_ranges` row to `[start, end, name, kind, owner]` —
      # owner-scoped ordering. A 24 bundle folds as "owner = nil", which the predicate reads as
      # "cannot order", under-shadowing `module_function` defs whose only table evidence is the row
      # itself.
      # 26: issue #1123 gives each seed bundle a `prepends` table — the instance-ancestor ORDER of a
      # class's `prepend`ed modules, which `Scope#user_def_through_ancestors` searches ahead of the
      # class's own `def`s. A pre-26 bundle would fold as "prepends nothing": the warm run would answer
      # the pre-fix MRO where a cold run answers the prepended module, exactly the `--verify-incremental`
      # divergence 14 was bumped for (and a silently WRONG dispatch answer, not a withheld check).
      # 27: issue #1173 re-MEANs each seed bundle's `includes` VALUES without changing their shape: the
      # lists now store instance-ancestor SEARCH order (nearest first, prepends ahead of includes)
      # instead of call order — the same flip 17 made for def-row `nesting`. A pre-27 blob deserialises
      # cleanly and would serve the old call order on a warm run while a cold run searches nearer-first:
      # `include A; include B` would resolve A's methods where a cold run resolves B's — the
      # `--verify-incremental` divergence 14 was bumped for.
      # 28: issue #1120 gives each seed bundle a `refinements` table — the `def`s of every `refine X do … end`
      # body, which `call.undefined-method` reads where a `using` of the refining module is in effect. A
      # pre-28 bundle would fold as "refines nothing", and a warm run would report a refined call a cold run
      # declines.
      # 29: issue #1367 gives each seed bundle a `global_write_census` — the globals its `alias` statements name and
      # the `write` / `to_str` / `to_int` / hatch definitions and top-level mixins it holds, which the `global.*`
      # write rules decline on project-wide. A pre-29 bundle would fold as "none of those", and a warm run would
      # report a write a cold run exempts.
      # 30: issue #1536 gives each seed bundle a `source_rbs_digest` — the digest of what every loaded source-RBS
      # synthesizer contributes for the file — which ADR-89 WD1 now compares beside `declaration_signature`
      # in place of switching the gate off whenever `rigor-rbs-inline` is configured. A pre-30 bundle
      # carries none, which the session reads as "unknown" and so as moved: sound, but every first edit to
      # each file would re-analyse the whole project, so the gate rejects the blob and the next run is cold.
      # 31: issue #1574 digests `plugin_fact_digest` and a seed bundle's `source_rbs_digest` with
      # {ValueDigest} instead of over `Marshal.dump` bytes, so the same value digests alike whether a producer
      # computed it or its cache entry served it. A pre-31 digest is in the old form and would never match, so
      # the next run would go cold anyway; the bump makes that a clean miss instead of a "plugin fact surface
      # changed" note that nothing changed.
      # 32: each seed bundle gains an `unpositioned_mixins` table — the file's mixin edges whose order is not a
      # fact (`Scope::DiscoveryIndex#unpositioned_mixins`), which an ancestor-order reader declines on. A pre-32
      # bundle would fold as "every edge positioned", and a warm run would answer an order a cold run declines.
      # 33: the mixin producers change what a seed bundle holds (#1587 — the prepend table keeps every statement,
      # and a both-kind module or a repeated `extend` is named unpositioned), so a pre-33 bundle folds as the
      # collapsed, positioned table and a warm run would answer an order a cold run declines.
      # 34: #1592 — an `extend` or a `class << self` include inside a block the extends walk used to skip is now
      # recorded and named unpositioned, so a pre-34 bundle folds as if the edge did not exist.
      # 35: ADR-119 WD1 — each seed bundle gains a `siblings` Hash, the `possible_*` / `contested_*` siblings of the
      # `Scope::DiscoveryIndex` members that may admit a possible fact. Every sibling is empty until a producer
      # fills one, so a pre-35 bundle folds as "no possible fact", which is what it would hold today; the bump keeps
      # that true once one does.
      # 36: ADR-119 WD3 — the def-contribution producers fill those siblings, so a pre-36 bundle folds an unchanged
      # file's conditional `def` as certain and a warm run would answer a definer a cold run declines.
      # 37: ADR-119 WD3 — the visibility walk fills `contested_discovered_method_visibilities`, which a pre-37 bundle
      # carries empty.
      # 38: issue #1898 — the payload gains `effect_plugin_digest`, the plugin effect-fact digest the collections were
      # stamped under, which a recheck now checks before its served collections reach the envelope pass. A pre-38
      # blob carries none, so the gate rejects it and the next run is cold.
      # 39: issue #1984 — the visibility walk records the singleton slots (`[:singleton, name]`) and contests the ones
      # two files disagree on, which a pre-39 bundle carries none of, so a warm run would answer a singleton call a
      # cold run reports.
      # 40: issue #1553 — the payload gains `plugin_reads`, the plugin reads each analysed file's last analysis made,
      # which a recheck validates to put a reader of a changed input into the closure. A pre-40 blob carries none,
      # so its readers would be served stale; the gate rejects it and the next run is cold.
      # 41: issue #1583 — the payload gains `discovery_digests`, the packed digest of each file a run over path
      # arguments discovered without analysing, which a recheck compares to re-baseline when one moved. A pre-41
      # blob carries none; the gate rejects it and the next run is cold.
      # 42: issue #2184 — a `deferred_ranges` row for a `def` inside a block now carries the method's name, and a
      # literal-named `define_method` / `define_singleton_method` call adds a row. A pre-42 bundle carries neither,
      # so a warm run would report a top-level block call that a cold run declines.
      # 43: issue #2020 — the payload gains `plugin_disclosures`, the run-scoped plugin rows each analysed file's
      # last analysis registered, which a recheck replays for the files it serves. A pre-43 blob carries none, so
      # its rechecks would drop every such row; the gate rejects it and the next run is cold.
      # 44: PR #2286 review M1 — the payload gains `synthetic_surface_digest`, the ADR-16 synthetic-method index's
      # {Rigor::Inference::SyntheticMethodIndex#surface_digest} at the run the cache was built under, which a recheck
      # compares to re-baseline when a class-body DSL edit moved it. A pre-44 blob carries none; the gate rejects it
      # and the next run is cold.
      # 45: issue #1154 — each seed bundle's `global_write_census` also records the ivar writers the declared-parameter
      # credit reads (`[:ivar_set, name]`, `[:ivar_set_class, class]`, `[:own_write, class, name, path]`), which a
      # pre-45 bundle carries none of, so a warm run would credit an ivar write a cold run declines.
      # 46: issue #2314 — each seed bundle's `global_write_census` also records the global writers
      # (`[:global_writer, name, method]`) the statement walk reads past a call; a pre-46 bundle carries none, so a
      # warm run would keep a global's binding a cold run forgets.
      # 47: issues #2079 / #2170 — each seed bundle's `global_write_census` also records each instance-side ivar
      # write's coarse value (`[:own_write_type, class, name, value, path]`), which the class-ivar census joins across
      # files and along the chain; a pre-47 bundle carries none, so a warm run would keep a seed a cold run widens.
      # 48: issue #1237 — a `return_summaries` key may carry a third element, `true`, for a call key a splat call
      # observed, which the gate re-drives with no positional correspondence. A pre-48 summary holds such a call under a
      # positional key the engine bound as one argument, so a warm run would re-drive it the old way.
      # 49: issue #3116 — a `return_summaries` entry for a def observed under more keys than the per-def cap is
      # `{ keys: [], returns: [], effects:, overflow: true }`. A pre-49 summary holds the first eight keys of such a
      # def with no marker, so a warm run would skip the reader of a key it never recorded.
      # 50: issue #3160 — a `return_summaries` entry holds every key under which a current reader observes the def,
      # merged across the runs that observed them, and a def whose keys cannot all be listed has no entry (the
      # `overflow` form of 49 is gone). A pre-50 summary holds only what the last run that analysed the def's file
      # saw, so a warm run would skip a reader added, or left out of that run, since.
      # 51: issue #3180 — a reader the ADR-89 WD2 gate skipped holds the dependency edges the gate's probe recorded
      # for the def it passed, and the summaries hold the keys that probe observed. A pre-51 snapshot's skipped
      # readers lack the edges and keys of whatever a gate-passed def came to reach, so a warm run would skip them.
      # 52: issues #3186 / #3187 — a `return_summaries` entry also holds `guard_constants`, the published-constant
      # spellings the truthiness rule's one hop reads in the def's body, and a gate-skipped reader holds the plugin
      # reads and run-scoped registrations the gate's probe made. A pre-52 snapshot's skipped readers lack those
      # plugin rows, so a warm run would serve them past an edit of what the plugin read.
      # 53: issue #3536 — a `return_summaries` entry's `returns` are {ValueDigest.exact_digest} keys of the return
      # types (nil for a type with none) in place of their `describe(:short)` strings, which two unequal types can
      # share. A pre-53 summary holds the strings, and a string compares equal to no key, so a warm run over one
      # would only lose the gate; the bump drops it rather than carry the two forms side by side.
      # 54: issue #3535 — the payload gains `pre_eval_publication`, the `pre_eval:` constant publication the run's
      # files were analysed under (`{qualified name => exact type key}`), which a recheck diffs against the one it
      # types to re-check the readers of a constant that moved. A pre-54 blob carries none, which reads as unknown
      # and so re-analyses the project; the gate rejects it and the next run is cold.
      # 55: ADR-134 slice F3, issue #3537 — each seed bundle gains `parse_contexts`, `{path => digest}` of what the
      # file's magic comments make of its code (`ScopeIndexer::ParseContext`), and every def fingerprint (a bundle def
      # row's and a `symbol_fingerprints` value) is taken under it, as is the bundle's `declaration_signature`. A
      # pre-55 fingerprint is of the def's slice alone and equals no new one, so a warm run over such a snapshot would
      # read every def of every changed file as edited; the bump rebuilds it cold instead.
      # 56: ADR-134 slice F4, issue #3538 — the payload gains `header_anchors`, the compact headers the cross-file
      # fold re-anchored at the run that wrote the snapshot (`{name by nesting => settled name}`), which a recheck
      # compares with the ones it folds; a move re-analyses the project. A pre-56 blob carries none, which reads as
      # unknown and so re-analyses the project too; the gate rejects it and the next run is cold.
      # 57: issues #3582 / #3583 — a seed bundle's `includes` / `prepends` hold the modules a bound mixin argument
      # names (`HELPER = Polite; include HELPER` records `Polite`), and its `unpositioned_mixins` gain a `:bound` side,
      # the first segments of those references, which the project fold reads to decline one another file redirects. A
      # pre-57 bundle holds the alias name and no `:bound` side for an unchanged file, so a warm run would fold it as
      # the old walk read it; the bump rebuilds it cold instead.
      # 58: ADR-137 slice S1, issue #3774 — each seed bundle gains `surface_writes`, the file's surface-write rows. A
      # pre-58 bundle carries none for an unchanged file, so a warm run would fold the project without them; the bump
      # rebuilds it cold instead.
      # 59: issue #4193 — a seed bundle's `parameter_envelopes` mark a `def` that declares `&nil` with a fourth
      # element, which `call.block-not-accepted` reads. A pre-59 bundle holds the three-element envelope for an
      # unchanged file, so a warm run would stay silent where a cold run fires; the bump rebuilds it cold instead.
      # 60: issue #4147 — a replayed `definition_build_failures` tuple gains a seventh slot, RBS's own message,
      # which the row quotes. A pre-60 tuple holds none, so a warm run would word the row differently from a cold
      # one; the bump rebuilds it cold instead.
      # 61: issue #2851 — a seed bundle's `parameter_envelopes` hold a `<declared:K>` mark per constant the file
      # declares by a `class` or `module`, or names in an `autoload` or `remove_const`. A pre-61 bundle holds none for
      # an unchanged file, so a warm run would report a union a cold run is silent on; the bump rebuilds it cold
      # instead.
      SCHEMA = 61

      # The persisted per-file state.
      # `cache` maps an analyzed file to its diagnostics.
      # `sources` maps a consumer to the source files it read from.
      # `digests` maps a file to its content digest at analysis time.
      # `analyzed` is the ordered analyzed-file list.
      # ADR-46 slice 4:
      # `symbol_sources` maps a consumer to { source_path → the "ClassName#method" names it read }.
      # `ancestry_sources` maps a consumer to the source paths it read for class ancestry.
      # `symbol_fingerprints` maps a path to { "ClassName#method" => sha256_hex }.
      # ADR-46 slice 3:
      # `missing` maps a consumer to the "kind:name" keys it looked up and missed.
      # `class_decls` maps a path to the qualified class names it declares.
      # Issue #644:
      # `constant_decls` maps a path to that file's constant PUBLICATION CENSUS,
      # `{qualified name => [literal] | :unpublishable}`. The descriptor is what the recheck diffs: a name's
      # published answer is a function of the whole project's write set for it, so a value edit, a write
      # becoming unpublishable, or a second declarer appearing / going away all move the answer without
      # moving the name set.
      # ADR-85 WD2:
      # `seed_bundles` maps an analyzed path to its per-file discovery contribution (plain-data tables +
      # `(node_id, name, fingerprint)` def-node handles + content digest), so a warm recheck rebuilds the
      # cross-file index by folding bundles instead of parsing every file.
      # ADR-88 WD1:
      # `plugin_fact_digest` is a SHA-256 hex fingerprint of the plugin fact surface at the run that wrote the
      # snapshot (or nil for a plugin-free project). A warm recheck recomputes it and, on a mismatch, discards
      # the snapshot and runs a full analysis — the guard for a plugin sig/catalog edit that the global
      # fingerprint cannot see.
      # ADR-89 WD2:
      # `return_summaries` maps a `[path, "Class#method" | "Class.method"]` to the callee's persisted
      # behavioural surface `{ keys:, returns:, effects:, guard_constants: }` — the observed `[receiver, arg_types]`
      # call keys (issue #1237: `[receiver, arg_types, true]` for a key a splat call observed)
      # (Marshal-clean type tuples), the {ValueDigest.exact_digest} key of each return type (issue #3536; nil for
      # a type with no key, which never compares equal), the content-mutated
      # parameter positions, and (issue #3186) the published-constant spellings the body reads.
      # A recheck re-evaluates a declaration-stable changed callee at these keys and,
      # when every return, the effects and the spellings are unchanged, skips its symbol dependents.
      # Issues #3116 / #3160 — an entry
      # holds every key under which a current symbol dependent observes the def; a def whose keys cannot all be
      # listed (more than the per-def cap, among others) has no entry, and the recheck never skips its dependents.
      # ADR-67 WD6c lift:
      # `param_table` is the `parameter_inference:` seed table (`[class, method, kind] => {param => Type}`)
      # the run that wrote the snapshot seeded its analysis from — `{}` when the gate is off. A recheck
      # recomputes the table fresh (the pre-pass is whole-project by design) and diffs it against this copy;
      # a changed entry invalidates the callee's file and its symbol dependents. The types are Marshal-clean
      # by the session's per-entry filter; a dropped entry re-checks its callee, the conservative direction.
      # ADR-103 WD13 / issue #382 — the effects sidecar, ADR-46's half of "one cache, two identities, one
      # extra slot":
      # `effect_collections` maps an analyzed path to the {Rigor::Effects::FileCollection} that file
      # contributed (`{}` when collection is off), so a recheck re-collects only the changed closure and
      # serves the rest from here. The propagated table is NEVER stored — it is recomputed from the merged
      # whole every run, because a leaf's summary reaches every caller and a stored table would have to be
      # invalidated by all of them.
      # `effects_identity` is {Rigor::Effects::Identity.digest} at the run that wrote them (nil when
      # collection was off). It is a SEPARATE gate from the global `fingerprint`: the `effects:` block is
      # deliberately absent from `Configuration#to_h`, so turning collection on invalidates no diagnostics,
      # and a vocabulary / catalogue / `effects:` change must invalidate the summaries alone.
      # Issues #796 / #794 — the run-level rows a narrowed run replays instead of re-deriving; see
      # docs/internal-spec/cache.md § "Run-level rows the snapshot carries" for why exactly these two are
      # fresh under the fingerprint and why no other `.rigor.yml`-level row may join them.
      # Issue #1583 — `discovery_digests` maps each file a run over path arguments discovered but did not analyse
      # (#684's widening to the configured `paths:`) to its ADR-87 packed stat-digest entry; `{}` on a run over
      # the configured paths. A recheck that finds one moved, or the set changed, re-baselines.
      # Issue #1898 — `effect_plugin_digest` is {Rigor::Effects::PluginFacts#digest} at the run that collected
      # `effect_collections` (nil when collection was off). A plugin stamps its attributions and edges into a file's
      # collection, and `effects_identity` is plugin-blind (it is compared before any plugin loads), so the session
      # compares this one after the recheck has loaded them.
      # Issue #2020 — `plugin_disclosures` is {Analysis::RunDisclosureLedger#to_h}: `files`, each analysed file's
      # run-scoped plugin rows ({Plugin::Base#disclose_once} / {Plugin::Base#emit_once}) from its last analysis, which a
      # recheck replays for the files it serves, and `reads`, the boundary rows per `[plugin id, key]` that make one
      # stale.
      # Issue #3535 (ADR-134 slice F2) — `pre_eval_publication` is the `pre_eval:` constant publication as a carried
      # part: `{qualified constant name => key}` for every constant the listed files published at the run that wrote
      # the snapshot, the key being the published type's {ValueDigest.exact_digest} (nil for a type with no key,
      # which never compares equal). `{}` when nothing was published. The publication is typed against the
      # project's definitions, so the fingerprint's `pre_eval:` part (the listed files' bytes) does not bound it; a
      # recheck types it again and re-checks the `constant:` readers of every name whose key moved, appeared or
      # vanished. nil in a payload built without it reads as unknown, and the recheck re-analyses the project.
      # Issue #3538 (ADR-134 slice F4) — `header_anchors` is the fold's re-anchored compact headers at the run that
      # wrote the snapshot, `{name the header has by its nesting => name the fold settled}`; `{}` when it re-anchored
      # none. A row moves with an edit to a file that names neither the header nor its class, so a recheck compares
      # the table with the one it folds and re-analyses the project when they differ. nil reads as unknown.
      Payload = Data.define(:cache, :sources, :digests, :analyzed,
                            :symbol_sources, :ancestry_sources, :symbol_fingerprints,
                            :missing, :class_decls, :constant_decls, :seed_bundles, :plugin_fact_digest,
                            :return_summaries, :param_table,
                            :effect_collections, :effects_identity, :run_level_rows,
                            :effect_plugin_digest, :plugin_reads, :discovery_digests, :plugin_disclosures,
                            :synthetic_surface_digest, :pre_eval_publication, :header_anchors) do
        # `effect_plugin_digest` defaults to nil so a payload built without it (an older caller, a spec fixture)
        # reads as "unknown", which the session treats as moved. `plugin_reads` defaults to no reads, and
        # `discovery_digests` to no discovery-only files, and `plugin_disclosures` (#2020) to no replayed rows.
        # `synthetic_surface_digest` defaults to nil, the empty index's digest: a run that builds a non-empty one
        # reads it as moved. `pre_eval_publication` (#3535) defaults to nil, unknown: a recheck re-analyses the project.
        def initialize(effect_plugin_digest: nil, plugin_reads: {}, discovery_digests: {}, plugin_disclosures: {},
                       synthetic_surface_digest: nil, pre_eval_publication: nil, header_anchors: nil, **rest)
          super
        end
      end

      # Issues #796 / #794 — the run-level rows the snapshot carries: one member per run-level fact declared
      # `replay` ({Analysis::Runner::RunLevelFacts}, ADR-116 WD3). Today that is `definition_build_failures`,
      # the reported per-class detail list ({Environment::RbsLoader#definition_build_failures}), and
      # `hkt_scan_failure`, the `[error_class, first_line, frame, stage]` tuple
      # ({Rigor::Environment#hkt_scan_failure}), nil when the scan succeeded — which is why the presence of
      # this object, not the tuple, is what says a replay is available. Declaring another fact `replay`
      # changes this shape, so it bumps {SCHEMA}.
      RunLevelRows = Data.define(*Analysis::Runner::RunLevelFacts.replayable_names)

      # The global fingerprint that gates a snapshot load: a digest of the inputs whose change requires a full
      # rebuild — the engine version + schema, the engine's own SOURCE when the version does not pin it, the
      # resolved configuration, the analysis **roots** (the path arguments, e.g. `["lib"]`, NOT the expanded
      # file list — so a snapshot is keyed to an invocation's roots but adding / removing a file under them is
      # handled incrementally by the session, not a full rebuild), the resolved gem set (the lockfiles
      # {Analysis::RunCacheKey.resolved_lockfile_paths} resolves — `bundler.lockfile:` / `rbs_collection.lockfile:`,
      # else `./Gemfile.lock` / `./rbs_collection.lock.yaml` — the same files the run-result key digests), the
      # project's own RBS (the `sig/` roots the environment actually loads: the explicit
      # `signature_paths`, or the auto-detected `<root>/sig` when `signature_paths` is nil), and the contents of
      # every `pre_eval:` file (its PATH is in the configuration, but an edit to a file outside the analysed
      # paths changes no analysed file, so it needs its own part). Built WITHOUT
      # constructing the RBS environment so the warm path can gate the load cheaply, before the costly env
      # build. The `--verify-incremental` gate is the safety net for any under-capture (it would surface as an
      # incremental-vs-full mismatch). Returns nil on any error → the caller falls back to a non-persisted run.
      #
      # Issue #285, wired here by #289 — every value in this snapshot is something the ANALYZER computed, so
      # `Rigor::VERSION` alone is not enough to identify what produced it. A version pins the engine's bytes
      # for a RubyGems install and for nothing else, so on a checkout a warm recheck served diagnostics a
      # pre-edit analyzer had computed: editing `lib/rigor/inference/*.rb` moved no ANALYZED file, the changed
      # set came back empty, and 357 unchanged files replayed their old answers.
      # {EngineSource.process_identity} closes it, and answers nil for a version-pinned tree — which adds no
      # part, so a released gem's fingerprint is byte-identical to the pre-#289 one and its warm snapshots
      # survive the upgrade untouched.
      #
      # Issue #1533 — `explain:` is the run's `--explain` flag. It adds `:info` rows to the per-file diagnostics
      # the snapshot caches, so a snapshot written without it holds none and one written with it holds rows a
      # plain run must not print. No part for the default, so every plain run's fingerprint is as it was.
      def self.fingerprint(configuration:, roots:, explain: false)
        bundler_lock, collection_lock = Analysis::RunCacheKey.resolved_lockfile_paths(configuration)
        parts = [
          "engine:#{Rigor::VERSION}:#{SCHEMA}",
          # #143 S2 — a seed bundle's def handles name their nodes by Prism's node ids, which are a function of the
          # parser as well as of the bytes, so bundles written under another Prism are another snapshot.
          "prism:#{Prism::VERSION}",
          "ruby:#{Analysis::RunCacheKey.running_ruby}",
          "config:#{Digest::SHA256.hexdigest(Marshal.dump(configuration.to_h))}",
          "roots:#{Array(roots).map(&:to_s).sort.join("\n")}",
          "gems:#{digest_file_if_present(bundler_lock)}",
          "rbs_collection:#{digest_file_if_present(collection_lock)}",
          "sig:#{digest_signature_paths(project_sig_roots(configuration))}",
          "pre_eval:#{digest_pre_eval(configuration.pre_eval)}"
        ]
        parts.concat(project_input_parts(configuration))
        identity = EngineSource.process_identity
        parts << "engine-source:#{identity}" if identity
        # Issue #1700 — the gated vendored signatures the run's source activates. A file that gains or drops a
        # `require "prime"` changes the environment every other file was analysed against, which no per-file
        # dependency edge records, so the whole snapshot goes. Scanned over the configured paths plus the roots'
        # files, the set the run's environment scans; no part when nothing is required, so every other
        # project's fingerprint is as it was.
        features = required_features(configuration, roots)
        parts << "required-features:#{features.join(',')}" unless features.empty?
        # ADR-116 WD5 — the snapshot's per-file rows and seed bundles are only as checked as the run that
        # wrote them ({Inference::DeclarationWalk::Shadow}); nil with the harness off adds no part.
        parts.concat(run_mode_parts(explain))
        Digest::SHA256.hexdigest(parts.join("\x00"))
      rescue StandardError
        # {EngineSource::Unavailable} lands here too, and nil is the answer it requires rather than one it
        # merely tolerates: an engine we cannot identify must DISABLE the snapshot, never fall back to the
        # version-only key that is the blind spot above. Nil does disable it on both sides —
        # {Analysis::IncrementalSession} guards the load AND the save on the fingerprint, so nothing stale is
        # read and no nil-keyed blob is written for the next equally-unidentifiable run to match against.
        nil
      end

      # Issue #2517 — a selected core is read like the project's own `sig/`, so an edit in place to one of its files
      # must drop the snapshot (and the language server's session, which keys on this fingerprint). No part for the
      # default core, so every other project's fingerprint is as it was.
      def self.extra_signature_parts(configuration)
        core_root_parts(configuration) + bundle_sig_parts(configuration)
      end
      private_class_method :extra_signature_parts

      def self.core_root_parts(configuration)
        core_root = configuration.core_root
        core_root.nil? ? [] : ["core:#{digest_signature_paths([core_root])}"]
      end
      private_class_method :core_root_parts

      # Issue #2987 — the bundle gems' own `sig/` directories the environment loads: which gems have one and what
      # their `.rbs` files hold. The lockfile digest above covers a gem's version, not a `sig/` appearing under an
      # unchanged version, nor an edit in place to one. Shared with the language server's session key. No part for a
      # project whose bundle holds none, so its fingerprint is as it was.
      def self.bundle_sig_parts(configuration)
        locked = Environment::LockfileResolver.locked_gems(
          lockfile_path: configuration.bundler_lockfile, project_root: Dir.pwd,
          auto_detect: configuration.bundler_auto_detect
        )
        dirs = Environment::BundleSigDiscovery.discover(
          bundle_path: configuration.bundler_bundle_path, project_root: Dir.pwd,
          auto_detect: configuration.bundler_auto_detect, locked_gems: locked.empty? ? nil : locked
        ).map(&:to_s).sort
        dirs.empty? ? [] : ["bundle-sig:#{dirs.join("\n")}:#{digest_signature_paths(dirs)}"]
      end
      private_class_method :bundle_sig_parts

      def self.required_features(configuration, roots)
        files = Analysis::PathExpansion.ruby_files(roots, configuration.exclude_patterns,
                                                   base: configuration.exclude_base)
        Environment::RequiredFeatures.for_configuration(configuration, files)
      end

      # ADR-10 slice 3, issue #1814 — the walked gems' versions: their method catalogue, their refinement table and the
      # constants they bind reach every file's checks, and the lockfile digest above does not cover a project with none.
      # No part for a project that lists no gem, so its fingerprint is what it was.
      def self.dependency_source_parts(configuration)
        rows = Analysis::RunCacheKey.dependency_source_entries(configuration).map do |row|
          [row.gem_name, row.gem_version, row.mode]
        end
        rows.empty? ? [] : ["dependency-source:#{rows.sort.inspect}"]
      end
      private_class_method :dependency_source_parts

      # The parts read off the project beside its configuration, in the order the fingerprint has always joined them:
      # the extra signature roots, the `dependencies.source_inference` gems, and the `rbs collection` parts.
      def self.project_input_parts(configuration)
        extra_signature_parts(configuration) + dependency_source_parts(configuration) + collection_parts(configuration)
      end
      private_class_method :project_input_parts

      # Issue #3030 — the `rbs.coverage.collection-not-installed` hint, a run-level row read off the working directory
      # that no other part covers. No part without a hint, so every other project's fingerprint is as it was.
      #
      # Issue #3468 — the installed `rbs collection` gem directories the lockfile lists: which exist (an empty one
      # still decides the ADR-72 overlays and the missing-gem row) and what their `.rbs` files hold. The
      # `rbs_collection:` part digests the lockfile alone, so an edit in place to an installed file, or a file or gem
      # directory added or removed, under an unchanged lockfile replayed the old answers. The directories are the
      # lockfile's, under its own `path:`, before the environment's skip lists ({Environment}), so a skipped gem's edit
      # drops the snapshot too: a needless rebuild, never a stale answer. Each file folds in through
      # {RbsDescriptor.signature_file_digest}, the per-file digest the plain run cache keys the same files by, so an
      # unreadable one is a marker rather than a raise. No part for a project without an installed collection.
      def self.collection_parts(configuration)
        hint = Analysis::RunCacheKey.collection_setup_hint(configuration)
        dirs = Environment::RbsCollectionDiscovery.discover(lockfile_path: configuration.rbs_collection_lockfile,
                                                            auto_detect: configuration.rbs_collection_auto_detect)
        dirs = dirs.map(&:to_s).sort
        [("rbs-collection-hint:#{hint}" if hint),
         ("collection-sig:#{dirs.join("\n")}:#{digest_signature_paths(dirs)}" unless dirs.empty?)].compact
      end
      private_class_method :collection_parts

      def self.digest_file_if_present(path)
        path = path&.to_s
        path && File.file?(path) ? Digest::SHA256.file(path).hexdigest : "absent"
      end
      private_class_method :digest_file_if_present

      # The parts naming how the run was asked to behave rather than what it reads: the ADR-116 WD5 shadow harness
      # (the snapshot's rows are only as checked as the run that wrote them; nil with the harness off) and
      # `--explain` (#1533).
      def self.run_mode_parts(explain)
        shadow = Analysis::ShadowHarness.cache_identity
        [("shadow-harness:#{shadow}" if shadow), ("explain:true" if explain)].compact
      end
      private_class_method :run_mode_parts

      # Content-digest every `pre_eval:` file in configuration order, so an edit to one invalidates the snapshot
      # even when it lies outside the analysed paths. A missing file digests as "absent", so creating it counts too.
      def self.digest_pre_eval(paths)
        digest = Digest::SHA256.new
        Array(paths).each do |path|
          digest << path.to_s << "\0" << digest_file_if_present(path.to_s) << "\0"
        end
        digest.hexdigest
      end
      private_class_method :digest_pre_eval

      # The `sig/` roots the environment loads for this configuration: the configured `signature_paths`, or the
      # auto-detected `<root>/sig` when those are nil ({Environment.project_signature_roots}).
      def self.project_sig_roots(configuration)
        Environment.project_signature_roots(configuration.signature_paths).map(&:to_s)
      end
      private_class_method :project_sig_roots

      # Content-digest every `.rbs` under the configured signature paths (sorted for determinism) so a project
      # RBS edit invalidates the snapshot. Sig trees are small; content (not mtime) keeps it stable across
      # checkouts. An unreadable file folds in a stable marker instead of raising (#3002).
      def self.digest_signature_paths(signature_paths)
        globbed = Array(signature_paths).flat_map do |entry|
          File.directory?(entry) ? RootedGlob.glob(entry, "**/*.rbs") : [entry]
        end
        files = globbed.select { |path| File.file?(path) }.sort
        digest = Digest::SHA256.new
        files.each { |path| digest << path << "\0" << RbsDescriptor.signature_file_digest(path) << "\0" }
        digest.hexdigest
      end
      private_class_method :digest_signature_paths

      # Issue #1867 — one snapshot FILE per fingerprint mode. A run whose fingerprint carries run-mode parts
      # (`--explain`, the ADR-116 shadow harness) keeps its own file so it neither reads nor overwrites the
      # plain run's warm snapshot, and the reverse. The plain file name is unchanged. The fingerprint still
      # carries the mode parts, so the files never cross-serve.
      def initialize(root:, explain: false)
        @path = File.join(root.to_s, "incremental", self.class.file_name(explain: explain))
      end

      # `snapshot.bin` for a plain run; `snapshot-<mode digest>.bin` when {run_mode_parts} is non-empty.
      def self.file_name(explain: false)
        parts = run_mode_parts(explain)
        return "snapshot.bin" if parts.empty?

        "snapshot-#{Digest::SHA256.hexdigest(parts.join("\x00"))[0, 12]}.bin"
      end

      attr_reader :path

      # The stored {Payload}, or nil when absent / unreadable / schema or fingerprint mismatch / corrupt.
      # Never raises.
      def load(fingerprint:)
        data = read_data
        return nil unless data && data[:fingerprint] == fingerprint

        payload_from(data)
      end

      # Issue #134 slice 2 — the same load against SEVERAL acceptable fingerprints, reading the blob once.
      # A reader that did not itself write the snapshot cannot know which analysis ROOTS it was written under
      # (`rigor check --incremental lib` and a bare `rigor check --incremental` produce different fingerprints
      # for the same project), and `#load` would have to re-inflate + re-unmarshal the whole blob per candidate.
      # The fingerprint that matched is returned alongside the payload so the caller can mix it into ITS own
      # cache key — the snapshot's identity is exactly what "these dependency edges came from that world" means.
      #
      # @param fingerprints — candidates, most-specific first.
      # @return `[matched fingerprint, payload]`, or nil on any miss.
      def load_any(fingerprints:)
        data = read_data
        return nil if data.nil?

        matched = Array(fingerprints).compact.find { |candidate| data[:fingerprint] == candidate }
        return nil if matched.nil?

        [matched, payload_from(data)]
      end

      # The raw stored Hash when it is present, readable, and schema-current; nil otherwise. Never raises —
      # a missing, corrupt, or stale-schema snapshot is a cold run, not an error (the ADR-45 invariant).
      def read_data
        data = Marshal.load(Zlib::Inflate.inflate(File.binread(@path))) # rubocop:disable Security/MarshalLoad
        data.is_a?(Hash) && data[:schema] == SCHEMA ? data : nil
      rescue StandardError
        nil
      end
      private :read_data

      def payload_from(data)
        Payload.new(
          cache: data[:cache], sources: data[:sources],
          digests: data[:digests], analyzed: data[:analyzed],
          symbol_sources: data[:symbol_sources] || {},
          ancestry_sources: data[:ancestry_sources] || {},
          symbol_fingerprints: data[:symbol_fingerprints] || {},
          missing: data[:missing] || {},
          class_decls: data[:class_decls] || {},
          constant_decls: data[:constant_decls] || {},
          seed_bundles: data[:seed_bundles] || {},
          plugin_fact_digest: data[:plugin_fact_digest],
          return_summaries: data[:return_summaries] || {},
          param_table: data[:param_table] || {},
          effect_collections: data[:effect_collections] || {},
          effects_identity: data[:effects_identity],
          run_level_rows: data[:run_level_rows],
          effect_plugin_digest: data[:effect_plugin_digest],
          plugin_reads: data[:plugin_reads] || {},
          plugin_disclosures: data.fetch(:plugin_disclosures, {}),
          discovery_digests: data.fetch(:discovery_digests, {}),
          synthetic_surface_digest: data[:synthetic_surface_digest],
          pre_eval_publication: data[:pre_eval_publication],
          header_anchors: data[:header_anchors]
        )
      end
      private :payload_from

      # Persist `payload` under `fingerprint`. Writes via a temp file + atomic rename so a concurrent reader
      # never sees a half-written snapshot. Returns true on success, false on any failure (never raises).
      def save(fingerprint:, payload:)
        FileUtils.mkdir_p(File.dirname(@path))
        raw = Marshal.dump(payload.to_h.merge(schema: SCHEMA, fingerprint: fingerprint))
        # #1507 — every `--incremental` run that analysed anything rewrites this whole blob, so its deflate is
        # on the edit path; see {Store::DEFLATE_LEVEL}.
        blob = Zlib::Deflate.deflate(raw, Store::DEFLATE_LEVEL)
        tmp = "#{@path}.#{Process.pid}.tmp"
        File.binwrite(tmp, blob)
        File.rename(tmp, @path)
        true
      rescue StandardError
        false
      end
    end
  end
end
