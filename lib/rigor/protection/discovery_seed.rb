# frozen_string_literal: true

require_relative "../inference/parameter_inference_collector"
require_relative "../inference/scope_indexer"
require_relative "../inference/project_seed_tables"
require_relative "../cache/incremental_snapshot"
require_relative "../cache/file_digest"
require_relative "../analysis/path_expansion"
require_relative "../analysis/buffer_binding"

module Rigor
  module Protection
    # Issue #260 — the cross-file knowledge Tier 2 hands to BOTH halves of a mutation measurement.
    #
    # Site selection and the kill oracle used to disagree by construction: the site filter judged a receiver
    # against a scope seeded with `discovered_classes`, so `Account.find` (with `Account` declared in a sibling
    # file) entered the denominator — while the oracle re-analysed each mutant through
    # `Runner.new(prebuilt:)#run_source`, whose cross-file discovery tables stay frozen-empty, so the same
    # receiver read `Dynamic` and NO mutation at that site could ever produce a diagnostic. Every admitted
    # cross-file site was therefore a guaranteed survivor: on Rigor's own `lib`, +2,183 sites bought +2,187
    # survivors and moved `killed` by −4.
    #
    # The answer (issue #260's recorded decision) is one table set, built once, threaded to both sides: the
    # {Mutator} base scope and {DiagnosticOracle}'s runner seam. This module builds that table set — the FULL
    # discovery bundle (`discovered_def_nodes`, `discovered_methods`, superclasses, includes, extends, …), not just
    # the class-identity slice site selection needed, because resolving `find` on `singleton(Account)` is what makes
    # the site killable.
    #
    # The shape is a plain Hash of {Scope::DiscoveryIndex} slot names, which is exactly what both consumers take:
    # `scope.discovery.with(**tables)` on one side, `Runner#project_scope_seed_tables` on the other.
    #
    # Built ONCE on the parent, before {CLI::MutationForkScan} forks, so children copy-on-write inherit it.
    # Nothing here crosses the marshal boundary (only per-file results do) — which matters, because the def-node
    # tables hold live `Prism::Node`s.
    module DiscoverySeed
      module_function

      # @param paths — the measured file set; the seed spans these files only, exactly as Tier 1's
      #   seed does. A class declared outside them stays unknown.
      # @param environment — the plugin-aware environment, built once by the caller.
      # @param target_ruby — Prism parse version for the parameter-inference pre-pass.
      # @param workers — worker count for that pre-pass (0 keeps it sequential).
      # @return frozen seed tables; empty when the paths yield nothing.
      def build(paths:, environment:, target_ruby:, workers: 0)
        tables = discovery_tables(paths)
        params = Inference::ParameterInferenceCollector.collect(
          files: paths, environment: environment, target_ruby: target_ruby, workers: workers
        )
        tables[:param_inferred_types] = params unless params.empty?
        tables.freeze
      end

      # Issue #254 — the per-file discovery *bundles* (ADR-85 WD2) the closure kill oracle re-folds once per
      # mutant. A bundle is one file's isolated contribution to the tables above, plus the content digest that
      # decides whether it is still valid; folding the whole set reconstructs exactly what {#discovery_tables}
      # builds. Built ONCE on the parent (before {CLI::MutationForkScan} forks, so children copy-on-write
      # inherit it), and cheap: ≈0.36s over Rigor's own 349-file `lib`.
      #
      # @param paths — the measured file set, in canonical (caller) order.
      # @return per-path bundles, the input {#tables_for_buffer} re-folds.
      def bundles(paths:)
        # Issue #3712 — a file whose walk defects contributes no bundle instead of failing the seed.
        index, _defect = Inference::ScopeIndexer.without_defective_paths(paths) do |remaining|
          Inference::ScopeIndexer.discovered_project_index_incremental(remaining, seed_bundles: {})
        end
        index.fetch(:bundles)
      end

      # Issue #254 — the seed tables for ONE mutant: every measured file's bundle folded back unchanged
      # EXCEPT the file `buffer` binds, which is re-walked from the buffer's bytes.
      #
      # This is where the substitution reaches change detection rather than only the analysis. The
      # incremental pass digests each path through the binding, so the mutated file's digest is the MUTANT's
      # and never matches its cached bundle — it is re-walked, and every dependent then reads the mutated
      # `def` bodies out of the seed instead of the ones still on disk. Without it a closure re-analysis
      # would resolve the clean method, produce no new diagnostic anywhere but the mutated file itself, and
      # report a plausible-looking effectiveness number that measured nothing new.
      #
      # ≈15ms over 349 files (one re-walk plus a whole-set fold), against ≈210ms for one mutant's analysis.
      #
      # @param paths — the measured file set, in the same order {#bundles} was built from.
      # @param bundles — that bundle set.
      # @param buffer — the mutant binding (logical path → mutant bytes).
      # @param constant_sources — ADR-124 — also carry the per-name writer paths (`constant_sources`), which a
      #   `prebuilt:` runner needs to retract a `pre_eval:` constant another file also assigns (#663).
      # @return frozen seed tables.
      def tables_for_buffer(paths:, bundles:, buffer:, constant_sources: false)
        fold_for_buffer(paths: paths, bundles: bundles, buffer: buffer, constant_sources: constant_sources).tables
      end

      # One fold of the bundles: the seed tables {#tables_for_buffer} answers, and the fold's CURRENT per-path bundle
      # set (a cached bundle reused as the same object, a re-walked file's refreshed, an unreadable file's absent).
      # A caller that keeps bundles across folds adopts `bundles`, so a file whose bytes moved is re-walked by one
      # fold and not by every later one (ADR-134 WD7).
      #
      # `bundles` and `renames` are also the fold view a site reader takes (`Reflection::DefinitionSites.for_fold`,
      # #143 S2): each file's own rows under the path the fold read it by, and the compact-header renames the fold
      # applied to them (`{name a file's rows carry => name the tables key}`), so a reader maps a key of `tables`
      # back to the rows of each declaring file.
      Fold = Data.define(:tables, :bundles, :renames) do
        # The bundle set a caller holding `held` keeps after this fold, keyed by its own `configured` spellings:
        # each path's refreshed bundle, except a path the fold read under another spelling (`spelled`, from
        # {DiscoverySeed.respell_for_buffer}). That one is the buffer's file, whose bundle here describes the
        # buffer's bytes, so its held bundle stays. `held` itself when the fold refreshed nothing.
        # The discovery index of `tables` alone, with no environment: what a site reader asks whether a key's slot
        # is possible or contested.
        def discovery = Scope::DiscoveryIndex::EMPTY.with(**tables)

        def adopted(configured, spelled, held)
          kept = {}
          configured.each_with_index do |path, index|
            bundle = spelled[index].equal?(path) ? bundles[path] : held[path]
            kept[path] = bundle if bundle
          end
          kept.size == held.size && kept.all? { |path, bundle| bundle.equal?(held[path]) } ? held : kept
        end
      end

      # {#fold_for_buffer} with defective files dropped (issue #3712): `[fold, first_defect]`. The
      # uncontained {#fold_for_buffer} stays for callers that must surface a defect (the oracle).
      def fold_contained(paths:, bundles:, buffer:, constant_sources: false)
        Inference::ScopeIndexer.without_defective_paths(paths) do |remaining|
          fold_for_buffer(paths: remaining, bundles: bundles, buffer: buffer, constant_sources: constant_sources)
        end
      end

      # {#tables_for_buffer} with defective files dropped (issue #3712): `[tables, first_defect]`.
      def tables_contained(paths:, bundles:, buffer:, constant_sources: false)
        fold, defect = fold_contained(paths: paths, bundles: bundles, buffer: buffer,
                                      constant_sources: constant_sources)
        [fold.tables, defect]
      end

      # {#tables_for_buffer}, with the refreshed bundles beside the tables.
      # @return a {Fold}.
      def fold_for_buffer(paths:, bundles:, buffer:, constant_sources: false)
        index = Inference::ScopeIndexer.discovered_project_index_incremental(
          paths, seed_bundles: bundles, buffer: buffer
        )
        tables = seed_tables(index)
        sources = index.fetch(:def_index).fetch(:constant_sources)
        tables = tables.merge(constant_sources: sources) if constant_sources && !sources.empty?
        Fold.new(tables: tables.freeze, bundles: index.fetch(:bundles),
                 renames: index.fetch(:def_index).fetch(:compact_header_renames))
      end

      # Issue #512 — the seed a one-shot probe (`rigor type-of`) can afford: the cross-file discovery tables for
      # the configured paths, folded from the per-file bundles a prior `rigor check --incremental` left in the
      # persistent snapshot, with `buffer`'s file (and any file whose bytes moved since) re-walked. A probe has
      # no business re-parsing the project — that is what made the first attempt cost twice a single-file probe —
      # so when there is no reusable snapshot this answers nil and the caller keeps its single-file scope. It
      # never writes the snapshot.
      #
      # The snapshot is reused only under the fingerprint a bare `rigor check --incremental` writes (roots = the
      # configured paths, the plain run mode): any other fingerprint, a different engine, configuration,
      # lockfile or `sig/` included, is a miss.
      #
      # @param configuration — the probe's loaded configuration.
      # @param buffer — the editor binding, or nil.
      # @return frozen seed tables, or nil when the snapshot cannot seed this project.
      def from_snapshot(configuration:, buffer: nil)
        paths = Analysis::PathExpansion.configured_files(configuration)
        return nil if paths.empty?

        payload = snapshot_payload(configuration)
        bundles = payload&.seed_bundles
        return nil if bundles.nil? || bundles.empty?

        spelled = respell_for_buffer(paths, buffer)
        # Issue #3712 — a file whose re-walk defects contributes nothing instead of crashing the probe.
        tables, _defect = tables_contained(paths: spelled, bundles: bundles, buffer: buffer, constant_sources: true)
        with_snapshot_param_table(tables, payload.param_table, configuration,
                                  paths: spelled, bundles: bundles, buffer: buffer)
      end

      # Issue #2282 — under `parameter_inference: true` the snapshot also carries the call-site parameter table the
      # writing run seeded its analysis from (`param_table`, ADR-67 WD6c), so a probe reads `@v = v` as `check`
      # does. The table is whole-project (a callee's parameter type comes from callers in other files), so it is
      # only as fresh as every file: it rides along ONLY when the fold re-walked nothing, that is, every path is a
      # snapshot bundle with an unchanged digest and no path was added, removed or replaced by the editor buffer.
      # Otherwise it is dropped, as {Analysis::IncrementalSession#fresh_param_table} recomputes rather than reuses
      # it. Absent when the gate is off or the table is empty, which keeps the bundle-only seed.
      def with_snapshot_param_table(tables, param_table, configuration, paths:, bundles:, buffer:)
        return tables unless configuration.parameter_inference
        return tables if param_table.nil? || param_table.empty?
        return tables unless snapshot_current?(paths, bundles, buffer)

        tables.merge(param_inferred_types: param_table).freeze
      end

      def snapshot_current?(paths, bundles, buffer)
        return false unless paths.size == bundles.size

        paths.all? do |path|
          cached = bundles[path]
          cached && cached[:digest] == Cache::FileDigest.hexdigest(buffer ? buffer.resolve(path) : path)
        end
      rescue SystemCallError
        false
      end

      # The configured file list with the entry that reaches `buffer`'s file respelled as the buffer's logical
      # path: the binding substitutes bytes only for a path spelled exactly as its logical path, while the
      # configured paths may be relative or reach the file through a symlink. `real_paths` is the memoised
      # `BufferBinding.real_path` of each entry when the caller keeps one.
      def respell_for_buffer(paths, buffer, real_paths: nil)
        return paths if buffer.nil?

        real = Analysis::BufferBinding.real_path(buffer.logical_path)
        paths.each_with_index.map do |path, index|
          entry_real = real_paths ? real_paths[index] : Analysis::BufferBinding.real_path(path)
          entry_real == real ? buffer.logical_path : path
        end
      end

      # The bare single-file scope, or that scope with `seed`'s tables folded in. The one place `rigor type-of` and the
      # language server's editor queries (#2282) fold a seed into a scope.
      def seeded_scope(environment:, seed:)
        base = Scope.empty(environment: environment)
        return base if seed.nil? || seed.empty?

        base.with_discovery(base.discovery.with(**seed))
      end

      def snapshot_payload(configuration)
        fingerprint = Cache::IncrementalSnapshot.fingerprint(configuration: configuration, roots: configuration.paths)
        return nil if fingerprint.nil?

        loaded = Cache::IncrementalSnapshot.new(root: configuration.cache_path).load_any(fingerprints: [fingerprint])
        loaded&.last
      end

      # The whole-project discovery tables, from the single-walk combined pass (one parse per file) that
      # {Analysis::Runner::ProjectPrePasses#discover} uses, mapped by the one list {Inference::ProjectSeedTables}
      # keeps (issue #1614). Empty tables are dropped so an empty seed stays `{}` and every consumer's "seed nothing"
      # branch keeps working.
      def discovery_tables(paths)
        # Issue #3712 — as {#bundles}: a defective file contributes nothing instead of failing the seed.
        index, _defect = Inference::ScopeIndexer.without_defective_paths(paths) do |remaining|
          Inference::ScopeIndexer.discovered_project_index_for_paths(remaining)
        end
        seed_tables(index)
      end

      # Maps a `{ classes:, def_index: }` discovery index onto the {Scope::DiscoveryIndex} slot names both consumers
      # take. Shared by the whole-walk ({#discovery_tables}) and bundle-fold ({#tables_for_buffer}) producers so a
      # mutant's seed and the parent's seed can never disagree about shape.
      def seed_tables(index)
        Inference::ProjectSeedTables.from_index(index)
      end
    end
  end
end
