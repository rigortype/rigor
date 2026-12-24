# frozen_string_literal: true

require "digest"

require_relative "environment/default_libraries"
require_relative "environment/required_features"
require_relative "environment/class_registry"
require_relative "environment/rbs_loader"
require_relative "environment/reflection"
require_relative "environment/reporters"
require_relative "environment/hkt_registry_holder"
require_relative "environment/failure_slot"
require_relative "environment/constant_type_cache_holder"
require_relative "environment/missing_gem_constant_index"
require_relative "environment/bundle_sig_discovery"
require_relative "environment/lockfile_resolver"
require_relative "environment/analyzer_gem_lines"
require_relative "environment/installed_gem_set"
require_relative "environment/rbs_collection_discovery"
require_relative "library_probe"
require_relative "environment/project_path_gems"
require_relative "environment/source_rbs_synthesis"
require_relative "plugin/isolation"
require_relative "cache/engine_source"
require_relative "environment/rbs_coverage_report"
require_relative "inference/synthetic_method_index"
require_relative "inference/project_patched_methods"
require_relative "inference/hkt_registry"
require_relative "builtins/hkt_builtins"
require_relative "builtins/predefined_constant_refinements"
require_relative "type_node/name_scope"
require_relative "type_node/resolver_chain"

module Rigor
  # The engine's view of the type universe outside the current scope. Slice 1 exposed only the class
  # registry; Slice 4 added the RBS loader, which threads through ExpressionTyper and MethodDispatcher to
  # type constant references and method calls that the literal-typer and constant-folding tiers cannot
  # answer.
  #
  # See docs/internal-spec/inference-engine.md for the binding contract.
  class Environment # rubocop:disable Metrics/ClassLength
    DEFAULT_PROJECT_SIG_DIR = "sig"
    private_constant :DEFAULT_PROJECT_SIG_DIR

    # `DEFAULT_LIBRARIES` is defined in the light `environment/default_libraries.rb` (required above) so the
    # ADR-87 WD4 boot-slimming probe can read it without loading the inference engine.

    # ADR-72 — a Gemfile.lock gem name mapped to the opt-in plugin id that ships the SAME core-ext RBS. When
    # that plugin's signatures are reachable the auto-overlay for the gem stands down, so the two never both
    # declare the methods (which would raise a duplicate-declaration error). Keyed on the gem name
    # `RbsCoverageReport` reports.
    GEM_OVERLAY_PLUGIN_IDS = { "activesupport" => "activesupport-core-ext" }.freeze

    # Issue #2857 — the `RbsCoverageReport` sources each gem's bundled overlay may load under, when they
    # differ from the ADR-72 `:missing` default every unlisted overlay keeps. `addressable` is the first
    # exception: its overlay exists to CORRECT the `Addressable::URI.parse` signature `rbs collection`
    # ships (`parse(nil)` returns nil; the collection declares `(String | URI) -> URI`), so it loads only
    # under `:rbs_collection` coverage, where the deferred-signature plan composes it over the collection
    # copy as an overload continuation. Under `:missing` coverage — no sigs at all — it stays unloaded:
    # the overlay's partial `Addressable::URI` declaration would make every member it omits a false
    # `call.undefined-method`, a worse answer than the `Dynamic` silence a sig-less gem already has.
    # Frozen arrays, not Sets: `Ractor.shareable?` rejects a Set even frozen (ractor_readiness_spec).
    GEM_OVERLAY_COVERAGE_SOURCES = { "addressable" => [:rbs_collection].freeze }.freeze
    GEM_OVERLAY_DEFAULT_COVERAGE_SOURCES = [:missing].freeze
    private_constant :GEM_OVERLAY_DEFAULT_COVERAGE_SOURCES

    attr_reader :class_registry, :rbs_loader, :plugin_registry, :dependency_source_index,
                :reporters, :name_scope,
                :synthetic_method_index, :project_patched_methods

    # Issue #3597 — the directory the project's `rbs_collection.lock.yaml` installs into
    # (`RbsCollectionDiscovery.install_root`), or nil without a lockfile. Signatures under it are a library's.
    attr_reader :rbs_collection_root

    # @param rbs_loader — when nil the environment is "RBS-blind"; useful
    #   in tests that want to assert how the engine behaves without RBS data. The default Environment wires
    #   the shared core loader, which is itself lazy: requesting an environment instance does NOT load RBS
    #   until a method or class query actually consults the loader.
    # @param plugin_registry — v0.1.1 Track 2 slice 7. The per-run plugin
    #   registry the inference engine consults at call sites for plugin `dynamic_return` rules. When nil
    #   (the default), no plugin-level return-type contribution participates — useful for tests, the
    #   `Environment.default` facade, and analyses that don't load plugins.
    # @param dependency_source_index — ADR-10 slice
    #   2b-ii. The per-run index of opt-in gem sources the dispatcher consults BELOW RBS dispatch. When nil
    #   (the default), no dep-source contribution participates and the dispatcher tier is a no-op.
    def initialize(class_registry: ClassRegistry.default, rbs_loader: nil, # rubocop:disable Metrics/ParameterLists
                   plugin_registry: nil, dependency_source_index: nil,
                   rbs_extended_reporter: nil, boundary_cross_reporter: nil,
                   source_rbs_synthesis_reporter: nil,
                   synthetic_method_index: nil, project_patched_methods: nil,
                   hkt_registry: nil, missing_rbs_gems: [], missing_rbs_bundle_path: nil,
                   rbs_collection_root: nil, analyzer_gem_mismatches: [])
      @class_registry = class_registry
      @rbs_loader = rbs_loader
      @plugin_registry = plugin_registry
      @dependency_source_index = dependency_source_index
      # ADR-pending — reporters live in a mutable container so long-lived integrations (LSP `ProjectContext`)
      # can swap them per `Runner.run` without rebuilding the env. The existing `#rbs_extended_reporter` /
      # `#boundary_cross_reporter` accessors below preserve the public lookup shape.
      @reporters = Reporters.new(
        rbs_extended: rbs_extended_reporter,
        boundary_cross: boundary_cross_reporter,
        source_rbs_synthesis: source_rbs_synthesis_reporter
      )
      @synthetic_method_index = synthetic_method_index || Inference::SyntheticMethodIndex::EMPTY
      @project_patched_methods = project_patched_methods || Inference::ProjectPatchedMethods::EMPTY
      # ADR-20 slice 2c + 2e — the per-env HKT registry consulted by the reducer when resolving `Type::App`
      # carriers. Defaults to {Inference::HktRegistry::EMPTY}; the {.default} / {.for_project} class methods
      # seed it with the bundled builtins (`json::value`, …) plus any `%a{rigor:v1:hkt_register /
      # hkt_define}` annotations the RBS loader exposes. The hkt_registry getter (defined below) MEMOIZES
      # the result of merging the base with the RBS scan so the scan is paid at most once per Environment
      # lifetime — and only when first consulted, leaving fast paths like `rigor check --cache-stats
      # --no-stats` from doing the RBS env build at all.
      @hkt_registry_base = hkt_registry || Inference::HktRegistry::EMPTY
      @hkt_registry_holder = HktRegistryHolder.new
      # Issue #784 — where either stage of the HKT-registry build (the plugin overlay, #791; the RBS
      # `type`-alias scan) records a raise, so it surfaces once for the run instead of once per file — or,
      # for the overlay, instead of aborting the run outright (see {#hkt_registry}).
      @hkt_scan_failure = FailureSlot.new
      @constant_type_cache = ConstantTypeCacheHolder.new
      # ADR-82 WD9 — `[gem_name, version, variants]` entries for the locked gems with no resolvable RBS. The
      # root-constant ownership index over them is built lazily (first unresolved constant read) so runs
      # whose constants all resolve never pay the entry-file scan.
      @missing_rbs_gems = missing_rbs_gems.freeze
      @missing_rbs_bundle_path = missing_rbs_bundle_path
      @rbs_collection_root = rbs_collection_root
      # Issue #4110 — the analyzer gems ({AnalyzerGemLines}) the project locks on another major than Rigor runs.
      @analyzer_gem_mismatches = analyzer_gem_mismatches.freeze
      @missing_rbs_gem_constants_holder = HktRegistryHolder.new
      @name_scope = build_name_scope
      freeze
    end

    # Issue #2883 — builds the RBS environment now, if it is not built yet, so typing never builds it. A no-op for an
    # environment with no loader. Answers the environment.
    def prepare_for_typing!
      rbs_loader&.prepare_for_typing!
      self
    end

    # ADR-20 slices 2e + 6 — lazy HKT registry getter. Merge order on first call: builtins (base) ← plugin
    # manifest aggregation ← RBS env scan. Last-write-wins on URI collisions so user-authored `.rbs` overlays
    # beat plugin entries, which beat the bundled JSON_VALUE. Memoised; single-threaded use only (under the
    # Ractor pool path each worker has its own Environment so cross-worker mutation is impossible; the LSP
    # single-publish-at-a-time invariant serialises here).
    #
    # BOTH stages are guarded (#784, #791): whichever raises is recorded on {#hkt_scan_failure} with the
    # stage that failed and the other stage still runs, so this getter never raises into its callers —
    # neither into a file's `analyze_body` rescue nor out of the run-owned demands, which have no rescue
    # above them at all.
    def hkt_registry
      @hkt_registry_holder.fetch do
        pre_scan = pre_scan_hkt_registry
        begin
          Inference::HktRegistry.scan_rbs_loader(
            @rbs_loader,
            base: pre_scan,
            reporter: rbs_extended_reporter
          )
        rescue StandardError => e
          # Issue #784 — the seam. This build is shared and memoised, and it is first demanded from inside
          # a file's analysis, so a raise here would otherwise land in every file's `analyze_body` rescue
          # and turn the whole run into N identical `internal analyzer error` rows (issue #776). Record it
          # and degrade to the pre-scan registry: analysis proceeds, HKT inference from RBS `type` aliases
          # reads its bound (`Dynamic[top]`, ADR-20 WD2), and the run surfaces ONE
          # `rbs.coverage.hkt-scan-failed` row. Not a silent skip — the row is `:error` and names the
          # exception and raise site — and the same shape as `RbsLoader#record_env_build_failure`.
          # Memoising the degraded registry is what keeps the scan from being re-attempted per file.
          record_hkt_registry_failure(e, stage: :scan)
          pre_scan
        end
      end
    end

    # Issue #791 — the OTHER build behind {#hkt_registry}, and the reason the seam covers two stages
    # rather than one. Aggregating the loaded plugins' manifest-declared HKT entries runs plugin-authored
    # code (`Plugin::Registry#hkt_overlay_registry` reads each manifest); before this it sat one line ABOVE
    # the #784 rescue, so a raise there escaped {#hkt_registry} entirely. Post-#788 that is not a per-file
    # crash storm but an uncaught abort: {HktRegistryHolder#fetch} memoises only on success, so the raise
    # is re-attempted at every demand, and the run-owned demands (`Runner::RunLevelFacts::Collect.hkt_scan_failure`
    # after the file loop, `Analysis::WorkerSession#drain_reporters`) sit outside any rescue.
    #
    # The degradation is narrower than the scan's: only the plugin overlay is dropped, and the RBS scan
    # still runs on top of the bundled base, so a user's own `.rbs` HKT registrations survive a plugin
    # defect. First-write-wins on the slot means a run whose overlay AND scan both raise reports the
    # overlay — the actionable one, since the plugin is what a user can remove.
    #
    # @return the registry the RBS scan is layered on top of.
    def pre_scan_hkt_registry
      return @hkt_registry_base unless @plugin_registry.respond_to?(:hkt_overlay_registry)

      @hkt_registry_base.merge(@plugin_registry.hkt_overlay_registry)
    rescue StandardError => e
      record_hkt_registry_failure(e, stage: :overlay)
      @hkt_registry_base
    end
    private :pre_scan_hkt_registry

    # Issue #784 — the `[error_class_name, first_message_line, raw_frame_or_nil, stage]` tuple the seam in
    # {#hkt_registry} recorded, or nil when both stages built (or were never demanded). `stage` is `:scan`
    # for the RBS `type`-alias scan and `:overlay` for the plugin-manifest aggregation (#791); it decides
    # the row's wording, because "the implicit HKT scan over RBS `type` aliases raised" would point a user
    # at their own `.rbs` for a plugin's defect. The run reads the tuple only after demanding
    # {#hkt_registry} itself — after the file loop on the sequential paths, at drain time in each pool
    # worker (the coordinator never analyses a file under the pool, so the drain is how its snapshot learns
    # the outcome: the #696 lesson), and from a resolved environment when the analyze set is empty — so the
    # row never depends on which files happened to be analysed.
    def hkt_scan_failure
      @hkt_scan_failure.value
    end

    def record_hkt_registry_failure(error, stage:)
      frames = error.backtrace || []
      frame = frames.find { |f| f.include?("/lib/rigor/") } || frames.first
      # `Class#name` is nil for an anonymous exception class; its nearest NAMED ancestor is the stable
      # description (`inspect` embeds an object address, which would make the row's text differ across
      # processes). Each String is frozen individually, not just the Array: the tuple crosses the fork
      # boundary Marshal-clean and the drain channel's stated invariant
      # ({Analysis::WorkerSession#drain_reporters}) is that its payload is also `Ractor.shareable?`, which a
      # shallow freeze over `chomp`'s fresh String would not satisfy.
      named = error.class.ancestors.find { |a| a.is_a?(Class) && a.name }
      @hkt_scan_failure.record([
                                 (error.class.name || "anonymous #{named&.name || 'Exception'}").dup.freeze,
                                 error.message.to_s.lines.first.to_s.chomp.freeze,
                                 frame&.dup&.freeze,
                                 stage
                               ])
    end
    private :record_hkt_registry_failure

    # ADR-82 WD9 — the gem name owning `root_constant_name`, when that gem is locked in the project's
    # Gemfile.lock, ships no resolvable RBS, and its entry file declares the constant at top level. Nil for
    # everything else — the caller then keeps the generic provenance cause. The index is built once, lazily,
    # from RubyGems metadata + a Prism parse of each gem's entry file; no gem code runs (see
    # {MissingGemConstantIndex}). Under the fork pool a worker that never meets an unresolved constant never
    # builds it.
    def missing_rbs_gem_owner(root_constant_name)
      return nil if @missing_rbs_gems.empty?

      index = @missing_rbs_gem_constants_holder.fetch do
        MissingGemConstantIndex.build(@missing_rbs_gems, bundle_path: @missing_rbs_bundle_path)
      end
      index[root_constant_name.to_s]
    end

    # Issue #4110 — whether the project's lockfile locks `gem_name` (`prism` or `rbs`) on another major than the copy
    # Rigor runs on, so the loaded RBS for that gem's namespace is the analyzer's release line, not the project's
    # ({AnalyzerGemLines}). The check rules read it to leave method existence and signatures on that namespace's
    # receivers unchecked.
    def analyzer_gem_line_mismatch?(gem_name)
      @analyzer_gem_mismatches.include?(gem_name.to_s)
    end

    # Backwards-compatible reporter accessors — every existing consumer (rbs_extended, method_dispatcher)
    # calls these. The frozen `@reporters` container is mutable for slot reassignment via
    # {#attach_reporters!} below.
    def rbs_extended_reporter
      @reporters.rbs_extended
    end

    def boundary_cross_reporter
      @reporters.boundary_cross
    end

    # ADR-32 WD6 — the per-run accumulator for synthesizer failure events. `Environment.for_project` records
    # `[:error, message]` returns from a plugin's `source_rbs_synthesizer` here so the Runner can emit
    # `source-rbs-synthesis-failed` `:info` diagnostics after analysis completes. Nil when no plugin
    # contributes a synthesizer.
    def source_rbs_synthesis_reporter
      @reporters.source_rbs_synthesis
    end

    # Replaces the env's per-run reporter slots. Intended for long-lived integrations (LSP `ProjectContext`)
    # that share one Environment instance across many `Runner.run` calls: each call attaches its own fresh
    # reporter pair so per-call diagnostic events stay scoped to that call rather than accumulating across
    # publishes.
    #
    # Single-threaded use only. Concurrent publishes against one Environment must serialise — the LSP
    # `Server` debouncer + synchronized writer already enforces this for the editor path. The Ractor pool
    # path builds a per-worker Environment and does not reach this surface.
    def attach_reporters!(rbs_extended_reporter:, boundary_cross_reporter:)
      @reporters.rbs_extended = rbs_extended_reporter
      @reporters.boundary_cross = boundary_cross_reporter
      nil
    end

    class << self
      # Issue #2883 — the shared default environment is built here too, not on the first `type_of` that needs it, so
      # code that types against it (`Scope.empty`, the narrowing defaults, the incremental session's summary
      # evaluator) never builds it from inside typing. A non-main Ractor keeps the lazy build.
      def default
        @default ||= new(
          rbs_loader: RbsLoader.default,
          hkt_registry: Builtins::HktBuiltins.registry
        ).freeze.tap { |environment| environment.prepare_for_typing! if Ractor.main? }
      end

      # Builds an Environment that consults the project's local signatures and any opt-in stdlib libraries on
      # top of RBS core.
      #
      # @param root — project root used to auto-detect the default signature path. Defaults
      #   to the current working directory.
      # @param libraries — additional stdlib libraries to load on top of
      #   {DEFAULT_LIBRARIES}. The final list is the union of the two, de-duplicated while preserving order.
      #   Pass an empty array (the default) to load only the defaults.
      # @param signature_paths — explicit list of `sig/`-style directories. When
      #   `nil` (the default), the canonical project layout `<root>/sig` is used if it exists, otherwise no
      #   signature path is loaded.
      # @param cache_store — persistent cache threaded into the underlying
      #   {Environment::RbsLoader} so constant lookups consult the cache. Pass `nil` (the default) to skip
      #   caching for this environment.
      # @param core_root — issue #2517 — a core signature directory loaded in place of the `rbs` gem's `core/`
      #   ({Configuration#core_root}); nil (the default) loads the gem's core.
      # @param eager — issue #2883 — whether the RBS environment is built here, before anything types. Typing then
      #   never builds it, so the core-root Frame the build reads (ADR-129 G1') is never read inside a `type_of`. The
      #   one caller that passes `false` is the runner's pre-cache build, which a warm result-cache hit must not pay
      #   for; it calls {#prepare_for_typing!} on the analysis path.
      # rubocop:disable-next Metrics/MethodLength, Metrics/ParameterLists
      def for_project(root: Dir.pwd, libraries: [], signature_paths: nil, cache_store: nil, # rubocop:disable Metrics/AbcSize
                      plugin_registry: nil, dependency_source_index: nil,
                      rbs_extended_reporter: nil, boundary_cross_reporter: nil,
                      source_rbs_synthesis_reporter: nil,
                      bundler_bundle_path: nil, bundler_auto_detect: false,
                      bundler_lockfile: nil,
                      rbs_collection_lockfile: nil, rbs_collection_auto_detect: false,
                      synthetic_method_index: nil, project_patched_methods: nil,
                      source_files: [], locked_gems: nil, required_features: nil, core_root: nil,
                      paths: nil, exclude_patterns: nil, exclude_base: nil, eager: true)
        resolved_paths = project_signature_roots(signature_paths, root: root)
        # O4 MVP — append per-gem `sig/` directories discovered under the target project's bundler install
        # root. Empty array when neither an explicit path nor auto-detection finds a bundle. Order: user
        # `signature_paths:` win first (semantic precedence inside `RbsLoader.build_env_for`); gem-shipped
        # sigs append last so user overrides stay authoritative.
        #
        # O4 Layer 3 — when a Gemfile.lock is available (explicit `bundler_lockfile:` or auto-detected next
        # to the project root), use the locked gem set to filter the discovered `sig/` directories. Stale
        # gems in the bundle install tree (out-of-band installs, version drift after a `bundle update`) are
        # silently dropped so only gems the project actually declares contribute RBS.
        #
        # #1064 — `locked_gems:` is that same map resolved by the caller. The Ractor pool passes it because
        # Bundler's parser cannot run in a non-main Ractor; every other caller leaves it nil and resolves here.
        locked = locked_gems || LockfileResolver.locked_gems(
          lockfile_path: bundler_lockfile,
          project_root: root,
          auto_detect: bundler_auto_detect
        )
        gem_sig_paths = BundleSigDiscovery.discover(
          bundle_path: bundler_bundle_path,
          project_root: root,
          auto_detect: bundler_auto_detect,
          locked_gems: locked.empty? ? nil : locked
        ).map(&:to_s)
        # ADR-82 WD9 — the resolved bundle root, so the missing-gem constant index reads each RBS-less gem's
        # entry file from the TARGET's bundle (not rigor's own — see `MissingGemConstantIndex`). Resolved
        # once here; passed through to the lazy index build.
        bundle_root = resolve_target_bundle_root(
          bundle_path: bundler_bundle_path, project_root: root, auto_detect: bundler_auto_detect
        )
        # O4 Layer 3 slice 2 — when `rbs collection install` has been run for the target project, parse the
        # resulting `rbs_collection.lock.yaml` and feed each gem's `<collection_path>/<name>/<version>/`
        # directory into `signature_paths:`. Stdlib-typed entries have no such directory; they load as libraries
        # (issue #2946, below). Skipped too are gems whose RBS rigor already loads from another source —
        # stdlib-extracted default gems (`cgi`, `logger`, …, shipped by the collection under a `git` source)
        # and the `data/vendored_gem_sigs/` bundle (`redis`, `nokogiri`, `pg`, …). `skip_gem_names:` passes
        # both sets so the collection copy doesn't double-declare against rigor's bundled RBS (the
        # `RBS::DuplicatedDeclarationError` hazard).
        # Issue #1700 — plus the gated vendored directories this run's source activates ({#feature_tokens}).
        # Issue #2946 — plus the lockfile's `source: { type: stdlib }` entries, as libraries ({BaseLibraries.resolve}).
        merged_libraries = (BaseLibraries.resolve(libraries, rbs_collection_lockfile: rbs_collection_lockfile,
                                                             rbs_collection_auto_detect: rbs_collection_auto_detect,
                                                             root: root) +
                            feature_tokens(required_features, source_files, libraries)).uniq
        # Issue #2441 — plus the project's own path gems ({ProjectPathGems}), whose collection copy would
        # double-declare the project's `sig/`.
        project_gems = ProjectPathGems.names(locked, paths: paths, root: root, exclude_patterns: exclude_patterns,
                                                     exclude_base: exclude_base || root)
        skip_gem_names = collection_skip_gem_names(merged_libraries) + project_gems.to_a
        collection_paths = RbsCollectionDiscovery.discover(
          lockfile_path: rbs_collection_lockfile,
          project_root: root,
          auto_detect: rbs_collection_auto_detect,
          skip_gem_names: skip_gem_names
        ).map(&:to_s)
        # Issue #3481 — the install root itself, whether or not it exists, rides the loader so the
        # run descriptor can list its gem directories even before any of them does.
        collection_root = RbsCollectionDiscovery.install_root(
          lockfile_path: rbs_collection_lockfile, project_root: root, auto_detect: rbs_collection_auto_detect
        )
        # Issue #3030 — a gem the project's `signature_paths:` already loads a copy of (a gem_rbs_collection working
        # tree next to its `_test/` lockfile) loads from there alone. The coverage classification below still sees
        # the whole list: the gem has RBS either way.
        covered_collection_paths = collection_paths
        collection_paths = RbsCollectionDiscovery.without_signature_path_copies(collection_paths, resolved_paths)
        # Issue #2978 — the collection copies of the locked gems whose own `sig/` the bundle discovery loaded.
        behind_gem_sig_paths = collection_paths_behind_gem_sigs(collection_paths, gem_sig_paths, locked)
        # ADR-25 — RBS signature directories contributed by loaded plugins via their manifest
        # `signature_paths:`. Resolved to absolute dirs by `Plugin::Base#signature_paths`; additive, ranked
        # below the user's explicit `signature_paths:` and above the opportunistic bundle / collection
        # discovery. A duplicate-declaration conflict degrades through the same O7 failure-memo path.
        plugin_sig_paths = plugin_registry ? plugin_registry.signature_paths.map(&:to_s) : []
        # ADR-72 — Gemfile.lock-gated bundled RBS overlays. For each locked gem whose coverage source its
        # overlay may load under ({GEM_OVERLAY_COVERAGE_SOURCES} — `:missing` for every overlay but
        # addressable's `:rbs_collection` correction, #2857) and that has a Rigor-bundled overlay, load that
        # overlay so its core-class extensions resolve (e.g. `Integer#minutes` on a Rails project) —
        # turning a systematic false `call.undefined-method` into a no-op while a project WITHOUT the gem
        # still sees the genuine diagnostic. Appended last so any RBS the project already supplies wins,
        # and skipped for a gem whose opt-in plugin twin is REACHABLE — loaded as a plugin, or wired in by
        # `signature_paths:` (#672) — so the two never both declare the methods. The paths ride in
        # `loader_signature_paths`, so the env cache descriptor digests them for free.
        # Issue #2441 — the project's own path gems are neither missing RBS nor overlay-eligible: the project's
        # `sig/` declares them, and an overlay (`data/gem_overlay/activesupport`) would collide with it.
        missing_gems, overlay_paths = missing_gems_and_overlay_paths(
          locked: locked.except(*project_gems), default_libraries: merged_libraries, bundle_sig_paths: gem_sig_paths,
          rbs_collection_paths: covered_collection_paths, plugin_registry: plugin_registry,
          signature_paths: resolved_paths, bundle_root: bundle_root
        )
        loader_signature_paths = resolved_paths + plugin_sig_paths + gem_sig_paths +
                                 collection_paths + overlay_paths
        # ADR-32 WD4 + WD5 — invoke each loaded plugin's `source_rbs_synthesizer` once per project source
        # file and collect non-nil `[filename, rbs_source]` pairs. The synthesizer-emitting plugin (currently
        # only `rigor-rbs-inline`) is responsible for its own fail-soft on parse errors per WD6; this loop
        # only filters `nil` returns.
        #
        # When a `cache_store` is supplied, each synthesizer invocation is memoised per `(file path + content
        # SHA, plugin id + version + config_hash)` — WD5's cache key — so a second run with unchanged source
        # skips the rbs-inline parse cost. The empty string is the sentinel for "no contribution" so the
        # Store (which treats `nil` as cache miss) can persist the no-contribution decision too.
        virtual_rbs = collect_virtual_rbs(plugin_registry, source_files, cache_store,
                                          source_rbs_synthesis_reporter)
        loader = RbsLoader.new(
          libraries: merged_libraries,
          signature_paths: loader_signature_paths,
          cache_store: cache_store,
          virtual_rbs: virtual_rbs,
          # Issue #610 — the plugin-contributed subset is loaded LAST and may stand down against a colliding
          # generic arity. Only the bundled plugins' own `sig/` is deferred: the user's `signature_paths:`,
          # the bundle walk and `rbs collection install` all stay authoritative.
          # Issue #2974 — the ADR-72 gem overlays are Rigor-shipped too, and deferred with them: an overlay member
          # the project's `sig/` also declares (`Integer#ordinalize`, `ActiveSupport::NumericWithFormat#to_fs`)
          # stands down member by member (#2422) instead of failing the class's definition build.
          deferred_signature_paths: plugin_sig_paths + overlay_paths,
          project_signature_paths: resolved_paths,
          # Issue #2978 — a gem's collection copy loads behind the gem's own `sig/`: each member that `sig/` (or any
          # other eagerly loaded signature file) declares stands down from the copy (#2422), and the rest loads.
          subordinate_signature_paths: behind_gem_sig_paths,
          # Issues #3030 / #3044 — the directories loaded as rbs loads a library, without the files below a
          # `_`-prefixed directory: the collection gem directories (each gem's `_test/` fixtures) and the bundled
          # gems' own `sig/` (the patches a gem keeps for its own type check, `sig/_patches/`). A directory the
          # project's `signature_paths:` or a plugin's manifest also names is read whole, as rbs reads `-I`.
          library_signature_paths: collection_paths + (gem_sig_paths - resolved_paths.map(&:to_s) - plugin_sig_paths),
          collection_root: collection_root,
          required_features: required_features || RequiredFeatures.scan(source_files, sig_paths: resolved_paths),
          core_root: core_root
        )
        # Issues #824 / #1075 — the rows ADR-112 WD5's consistency rule reports for members the project's
        # own `sig/` and an inline source both declare: an error per contradiction (or per refinement that
        # exceeds its own declared type), an `:info` per inline member dropped undecided. Recorded HERE
        # because this is where the reporter is: the run's `source_rbs_synthesis` stream already carries
        # WD12's "parsed but not honoured" rows, drains out of pool workers, and is regenerated (never cached)
        # on every run, so the member-level outcome needs no plumbing of its own. Costs nothing for a project
        # with no inline RBS: the loader's reader short-circuits on an empty `virtual_rbs`.
        record_member_consistency(loader, source_rbs_synthesis_reporter, root)
        # Issue #2517 — a selected core is built here, not lazily. The env is first demanded from inside a file's
        # analysis, under rescues that turn any raise into one `internal analyzer error` row per file; building it
        # now raises the {CoreRootError} once, before analysis, where the CLI reports it as a configuration error.
        # Issue #2883 — the default core is built here too (`eager:`), so no `type_of` builds the environment.
        # A non-main Ractor worker keeps the lazy build: the `rbs` gem's unshareable constants are unreadable there.
        eager && Ractor.main? ? loader.prepare_for_typing! : loader.verify_core_root!
        # ADR-20 slice 2c + 2e — seed hkt_registry with the bundled builtins. The Environment's
        # `#hkt_registry` getter then LAZILY merges in the RBS env scan on first call so fast paths that
        # don't consult HKT (e.g. `rigor check --cache-stats --no-stats`) don't pay the eager env-build cost
        # up front. URI collisions let the user-authored overlay win over the bundled builtin
        # (last-write-wins per ADR-20 OQ3 tentative).
        new(
          rbs_loader: loader,
          plugin_registry: plugin_registry,
          dependency_source_index: dependency_source_index,
          rbs_extended_reporter: rbs_extended_reporter,
          boundary_cross_reporter: boundary_cross_reporter,
          source_rbs_synthesis_reporter: source_rbs_synthesis_reporter,
          synthetic_method_index: synthetic_method_index,
          project_patched_methods: project_patched_methods,
          hkt_registry: Builtins::HktBuiltins.registry,
          missing_rbs_gems: missing_gems,
          missing_rbs_bundle_path: bundle_root,
          rbs_collection_root: collection_root,
          analyzer_gem_mismatches: AnalyzerGemLines.mismatched(locked)
        )
      end

      # The project-owned `sig/` roots a run reads: the explicit `signature_paths:` when given, else the
      # auto-detected `<root>/sig` (or none). Public so {Cache::IncrementalSnapshot} digests exactly the
      # directories the environment loads, including the auto-detected one a `nil` `signature_paths:` hides.
      # The default branch is {project_signature_root_candidates} narrowed to the directories that exist.
      def project_signature_roots(signature_paths, root: Dir.pwd)
        signature_paths || default_signature_paths(root)
      end

      # Issue #1619 — the single spelling of "the configured `signature_paths:`, else the conventional `sig`
      # directory", as the CANDIDATES a run watches whether or not they exist yet. {project_signature_roots}
      # narrows this to what the loader reads (a default only once it is a directory); the run slot's presence
      # rows and the incremental write guard take it whole, because a `sig/` appearing mid-run must move the
      # fingerprint and refuse the slot write — a question only a row for a path that need not exist can ask.
      def project_signature_root_candidates(signature_paths)
        signature_paths || [DEFAULT_PROJECT_SIG_DIR]
      end

      private

      # Issue #1700 — the `RequiredFeatures` library tokens for the gated vendored directories this run asks for:
      # each feature its source requires and each one the configuration's `libraries:` names. `required_features`
      # is the scan a caller already took; nil scans `source_files`. Whether a directory then loads is decided
      # by `RbsLoader.build_env_for` against the environment it builds.
      def feature_tokens(required_features, source_files, libraries)
        RequiredFeatures.tokens(required_features || RequiredFeatures.scan(source_files), libraries)
      end

      # The gem names an `rbs collection` copy must not double-declare against: the library list and every
      # vendored directory except a `RequiredFeatures`-gated one. A gated directory stands down for any other
      # copy of its declarations (`GatedSignatureGuard`), so the collection's copy is kept and wins.
      #
      # Issue #2971 — a `libraries:` name that is not an RBS library (`foogem`, collection-installed) is dropped by
      # the loader's `has_library?` filter, so it declares nothing to double-declare against; it stays out of the
      # skip set so the collection's copy still loads. Issue #2978 — that holds for a gem whose own `sig/` the bundle
      # loaded too: its collection copy loads behind that `sig/` ({.collection_paths_behind_gem_sigs}).
      def collection_skip_gem_names(library_names)
        LibraryProbe.loadable(library_names) + RbsLoader.vendored_gem_names.reject do |name|
          RequiredFeatures.gated_dir?(name)
        end
      end

      # Issue #2978 — the `collection_paths` (`<collection>/<name>/<version>/`) of the locked gems whose own `sig/` is
      # among `gem_sig_paths` ({BundleSigDiscovery.locked_names_of}, keyed by name and version).
      def collection_paths_behind_gem_sigs(collection_paths, gem_sig_paths, locked)
        return [] if collection_paths.empty? || gem_sig_paths.empty?

        names = BundleSigDiscovery.locked_names_of(gem_sig_paths.map { |dir| Pathname.new(dir) }, locked).to_set
        collection_paths.select { |path| names.include?(Pathname.new(path).parent.basename.to_s) }
      end

      def default_signature_paths(root)
        project_signature_root_candidates(nil).filter_map do |candidate|
          path = Pathname(root) / candidate.to_s
          path if path.directory?
        end
      end

      # ADR-82 WD9 — the resolved bundle root for the missing-gem constant index, doubling (ADR-90) as the
      # hand-off to the plugin isolation layer: ADR-39 target-library invocation (`Plugin::Inflector` →
      # activesupport, the Rack status table) can then require the analyzed project's own locked gems when
      # Rigor's host gem environment does not carry them — the standalone `gem install rigortype` case,
      # where activesupport is deliberately not a runtime dependency.
      # The hand-off is a module ivar, which a non-main Ractor may not write (`Ractor::IsolationError`) —
      # and every Ractor-pool worker builds its Environment inside its own Ractor, so an unguarded write
      # killed the whole backend at `WorkerSession#initialize` (#414). The resolution is deterministic per
      # configuration and `Runner`'s pre-passes already perform it on the main Ractor before the pool
      # spawns, so a worker reads the value the main set (a frozen String, hence shareable) and skips the
      # write. The local return value is unaffected, so the missing-gem constant index still gets its root
      # even when the write is skipped.
      def resolve_target_bundle_root(bundle_path:, project_root:, auto_detect:)
        bundle_root = BundleSigDiscovery.resolve_bundle_path(
          bundle_path: bundle_path, project_root: project_root, auto_detect: auto_detect
        )&.to_s
        Plugin::Isolation.target_bundle_root = bundle_root if Ractor.current == Ractor.main
        bundle_root
      end

      # The per-gem RBS coverage classification (locked gems against every resolution path), computed
      # once and consumed twice: its `:missing` rows become `[gem_name, version, variants]` entries for
      # the ADR-82 WD9 constant-ownership index, and the full row set feeds the ADR-72 overlay resolution,
      # which admits a gem when its row's source is one the gem's overlay may load under
      # ({GEM_OVERLAY_COVERAGE_SOURCES} — `:missing` by default, `:rbs_collection` for addressable).
      # Returns `[entries, overlay_paths]`.
      def missing_gems_and_overlay_paths(locked:, default_libraries:, bundle_sig_paths:,
                                         rbs_collection_paths:, plugin_registry:, signature_paths: [],
                                         bundle_root: nil)
        if locked.empty?
          return unlocked_missing_gems(default_libraries, bundle_sig_paths, rbs_collection_paths, bundle_root)
        end

        coverage = coverage_rows(locked, default_libraries, bundle_sig_paths, rbs_collection_paths)
        rows = coverage.select { |row| row.source == :missing }
        overlays = gem_overlay_paths(
          coverage: coverage, plugin_registry: plugin_registry, signature_paths: signature_paths
        )
        [index_entries(rows, locked), overlays]
      end

      # Issue #530 — a project with no `Gemfile.lock` still has gems on disk, and before this it handed the
      # ADR-82 WD9 index nothing, so every constant reaching into an RBS-less gem kept the generic cause and
      # the whole boundary reported as `engine_gap` rather than `add_rbs`. The installed set stands in for
      # the locked one ({InstalledGemSet} says why that stays honest), and only for the provenance index:
      # the second element is always empty because the ADR-72 overlays change what type-checks and so remain
      # gated on the project's own declaration.
      def unlocked_missing_gems(default_libraries, bundle_sig_paths, rbs_collection_paths, bundle_root)
        installed = InstalledGemSet.gems(bundle_path: bundle_root)
        return [[], []] if installed.empty?

        rows = missing_rows(installed, default_libraries, bundle_sig_paths, rbs_collection_paths)
        [index_entries(rows, installed), []]
      end

      # The constant-ownership index's input: each `:missing` row with every `[version, platform]` variant its
      # gem was locked (or found installed) under, because Bundler installs the variant matching the host —
      # `commonmarker-2.10.0-arm64-darwin/` under a lockfile whose representative is the `ruby` one (#1844).
      def index_entries(rows, gems)
        rows.map { |row| [row.gem_name, row.version, gems[row.gem_name]&.variants] }
      end

      def missing_rows(gems, default_libraries, bundle_sig_paths, rbs_collection_paths)
        coverage_rows(gems, default_libraries, bundle_sig_paths, rbs_collection_paths)
          .select { |row| row.source == :missing }
      end

      def coverage_rows(gems, default_libraries, bundle_sig_paths, rbs_collection_paths)
        RbsCoverageReport.classify(
          locked_gems: gems, default_libraries: default_libraries,
          bundle_sig_paths: bundle_sig_paths, rbs_collection_paths: rbs_collection_paths
        )
      end

      # ADR-72 — resolve the bundled RBS overlay directories to load for this project. A gem is eligible when
      # its coverage row's source is one the gem's overlay may load under ({GEM_OVERLAY_COVERAGE_SOURCES};
      # `:missing` for every overlay the map does not name) and its conflicting opt-in plugin twin (if
      # any) is NOT already reachable. Returns `[Pathname]`, deterministically ordered, or `[]` when no
      # eligible gem.
      #
      # "Reachable" is two questions, not one. The plugin being LOADED is the route ADR-72 anticipated. The
      # second is the route issue #672 found: a project that wires the plugin's signatures through
      # `signature_paths:` instead of `plugins:` reaches the same `.rbs` with no registry entry to key on, so
      # both halves loaded, `RBS::DefinitionBuilder` raised `DuplicatedMethodDefinitionError` for every class
      # they share, and each one silently degraded to `Dynamic[top]` — the run reported LESS while exiting 0.
      #
      # This method keeps the POLICY (which gem maps to which plugin id, and when an overlay is eligible at
      # all); `RbsLoader.bundled_overlay_twin_signatures_loaded?` answers the filesystem half, beside the
      # overlay-side answer to the same question, and carries the reasoning for why it asks what an entry
      # LOADS rather than what it looks like.
      def gem_overlay_paths(coverage:, plugin_registry:, signature_paths: [])
        return [] if coverage.empty?

        loaded_ids = plugin_registry ? plugin_registry.ids.to_set : Set.new
        eligible = coverage.filter_map do |row|
          next unless overlay_coverage_source?(row.gem_name, row.source)

          plugin_id = GEM_OVERLAY_PLUGIN_IDS[row.gem_name]
          next if plugin_id &&
                  (loaded_ids.include?(plugin_id) ||
                   RbsLoader.bundled_overlay_twin_signatures_loaded?(plugin_id, signature_paths))

          row.gem_name
        end.uniq.sort
        RbsLoader.gem_overlay_sig_paths(eligible)
      end

      # Whether `source` — a `RbsCoverageReport` source — is one `gem_name`'s bundled overlay may load
      # under: the gem's {GEM_OVERLAY_COVERAGE_SOURCES} entry when it has one, else ADR-72's `:missing`.
      def overlay_coverage_source?(gem_name, source)
        (GEM_OVERLAY_COVERAGE_SOURCES[gem_name] || GEM_OVERLAY_DEFAULT_COVERAGE_SOURCES).include?(source)
      end

      # ADR-32 WD4 + WD5 — for each project source file, invoke every plugin-registered synthesizer once and
      # collect non-nil returns. The returned array is `[[virtual_filename, rbs_source], ...]`; the loader
      # threads it through to `RbsLoader.new(virtual_rbs: ...)`.
      #
      # `virtual_filename` is the source file path prefixed with the plugin id so RBS parse errors point back
      # to the contributing plugin in their diagnostic location string.
      #
      # When no plugin declares a synthesizer (the common case), the registry's `source_rbs_synthesizers` is
      # empty and this method short-circuits to `[]` without walking the file list.
      #
      # WD5 — when `cache_store` is supplied, each (file, plugin) synthesizer call is memoised through
      # `Cache::Store` ({SourceRbsSynthesis.output_for}, which owns the key). The incremental session's
      # per-file digest (issue #1536) reads the same function, so the two can never disagree on what a file
      # contributed.
      def collect_virtual_rbs(plugin_registry, source_files, cache_store, reporter)
        return [] if plugin_registry.nil?

        synthesizers = plugin_registry.source_rbs_synthesizers
        return [] if synthesizers.empty?
        return [] if source_files.nil? || source_files.empty?

        result = []
        source_files.each do |path|
          synthesizers.each do |plugin, callable|
            outcome = SourceRbsSynthesis.output_for(plugin, callable, path, cache_store)
            outcome = interpret_synthesizer_outcome(outcome, plugin, path, reporter)
            next if outcome.nil? || outcome.empty?

            virtual_name = "virtual:#{plugin.manifest.id}:#{path}"
            result << [virtual_name, outcome]
          end
        end
        result
      end

      # ADR-32 WD6 / WD12 — route a synthesizer return value through the per-run reporter. The
      # synthesizer's contract (declared in
      # `plugins/rigor-rbs-inline/lib/rigor/plugin/rbs_inline.rb`) admits four return shapes:
      #   - `String` (non-empty)         → successful RBS source
      #   - `nil` / `""`                 → no contribution
      #   - `[:error, message]`          → parse failed (WD6)
      #   - `[:ok, source, [message…]]`  → synthesis SUCCEEDED, but an annotation was parsed and not
      #                                    honoured (WD12)
      # The error tuple is converted into a reporter entry + treated as "no contribution" so the analysis
      # pipeline continues. The WD12 tuple keeps its `source` — the file's other annotations are good, and
      # dropping them to report one omission would be a strictly worse trade. Reporter is `nil` for callers
      # that don't care (legacy Environment.new, tests).
      #
      # A cached entry written before WD12 is a bare `String`, which falls through the `is_a?(Array)` guard
      # unchanged, so no cache-descriptor bump is needed for the new shape.
      def interpret_synthesizer_outcome(outcome, plugin, path, reporter)
        return outcome unless outcome.is_a?(Array)

        case outcome[0]
        when :error
          record_synthesis_entry(reporter, plugin, path, outcome[1], :failed)
          nil
        when :ok
          Array(outcome[2]).each { |m| record_synthesis_entry(reporter, plugin, path, m, :not_honoured) }
          outcome[1]
        else
          outcome
        end
      end

      def record_synthesis_entry(reporter, plugin, path, message, kind)
        reporter&.record(plugin_id: plugin.manifest.id, path: path, message: message.to_s, kind: kind)
      end

      # ADR-112 WD5 / issue #1075 — turn each reported {MemberConsistency::Record} into a row on the
      # synthesis stream. A contradiction, or a refinement outside its own declared type, is a `:contradiction`
      # entry ({Analysis::CheckRules::RULE_CONTRADICTING_SIGNATURE}, an error), positioned at the `.rbs`
      # member when there is one: that file is real and its line is exact, where the inline member's position
      # lives in the synthesized RBS buffer, a document nobody has. An undecided pair keeps ADR-32 WD12's
      # `:not_honoured` row at the annotated `.rb` (line 1, as every entry on that stream is): the inline
      # signature was parsed and dropped, and WD12 forbids swallowing that. The silent outcomes — equal, or
      # merged to the more precise side — record nothing.
      #
      # The records are derived with a {MemberConsistency::RbsProof}, so a contradiction is proven from the
      # RBS hierarchy of core and stdlib classes, never from the analyzer process's loaded constants.
      def record_member_consistency(loader, reporter, root)
        return if reporter.nil?

        proof = MemberConsistency::RbsProof.new(loader)
        loader.member_consistency(proof: proof).each do |record|
          case record.outcome
          when :contradiction then record_member_contradiction(reporter, record, root)
          when :refinement then record_refinement_contradiction(reporter, record, root)
          when :undecided then record_member_undecided(reporter, record, root)
          end
        end
      end

      def record_member_contradiction(reporter, record, root)
        plugin_id, path = split_virtual_source_name(record.virtual_name)
        return if path.nil?

        reporter.record(
          plugin_id: plugin_id, path: path_relative_to(record.signature_path, root), line: record.signature_line,
          kind: :contradiction,
          message: "`#{member_label(record)}` is declared here and by an inline annotation in " \
                   "`#{path_relative_to(path, root)}`, and the two contradict: #{record.detail}. Rigor reads " \
                   "this `.rbs` declaration. Regenerate the signature, or fix the annotation, so that one " \
                   "of the two refines the other."
        )
      end

      def record_refinement_contradiction(reporter, record, root)
        plugin_id, path = split_virtual_source_name(record.virtual_name)
        path = record.signature_path if path.nil?
        return if path.nil?

        reporter.record(
          plugin_id: plugin_id.to_s, path: path_relative_to(path, root), line: record.signature_line,
          kind: :contradiction,
          message: "`#{member_label(record)}` refines its own signature to a type outside it: " \
                   "#{record.detail}. A `rigor:v1:` refinement may narrow the ordinary RBS contract, never " \
                   "contradict it, so one of the two is wrong."
        )
      end

      def record_member_undecided(reporter, record, root)
        plugin_id, path = split_virtual_source_name(record.virtual_name)
        return if path.nil?
        return record_variable_undecided(reporter, record, root, plugin_id, path) if
          MemberConsistency.variable_kind?(record.kind)

        reporter.record(
          plugin_id: plugin_id, path: path, kind: :not_honoured,
          message: "`#{member_label(record)}` is also declared in " \
                   "`#{path_relative_to(record.signature_path, root)}`, and Rigor cannot tell which of the two " \
                   "is the more precise (#{record.detail}), so the `.rbs` declaration binds and the inline " \
                   "signature was dropped. Left to collide the two would fail the class's definition build, " \
                   "and every call on it — real methods and typos alike — would read `Dynamic[top]`. Make " \
                   "one of the two a refinement of the other, or remove one, to settle which binds."
        )
      end

      # Issue #2440 — an instance variable declared by both sides with different types. `sig/` binds
      # (the coordinator's ruling on #2440, ADR-5): the row is `:info`, never `rbs.contradicting-signature`.
      def record_variable_undecided(reporter, record, root, plugin_id, path)
        reporter.record(
          plugin_id: plugin_id, path: path, kind: :not_honoured,
          message: "`#{member_label(record)}` is also declared in " \
                   "`#{path_relative_to(record.signature_path, root)}` with a different type " \
                   "(#{record.detail}), so the `.rbs` declaration binds and the inline one was dropped. " \
                   "RBS rejects two declarations of one instance variable, so only one can stay; " \
                   "regenerate the committed `.rbs` (`rbs-inline --output`) or align the two types."
        )
      end

      # `Demo#m` / `Demo.m` for a method, `Demo#@x` / `Demo.@x` for an instance / class instance variable.
      def member_label(record)
        separator = %i[singleton class_instance_variable].include?(record.kind) ? "." : "#"
        "#{record.class_name}#{separator}#{record.method_name}"
      end

      # Splits a virtual buffer name back into the pair {.collect_virtual_rbs} composed it from
      # (`virtual:<plugin id>:<source path>`). Limited to three fields so a path carrying a colon survives.
      # Returns `[nil, nil]` for a name in any other shape — a synthesizer channel this method does not own.
      def split_virtual_source_name(virtual_name)
        prefix, plugin_id, path = virtual_name.to_s.split(":", 3)
        return [nil, nil] unless prefix == "virtual" && plugin_id && !plugin_id.empty? && path && !path.empty?

        [plugin_id, path]
      end

      def path_relative_to(path, root)
        prefix = "#{root}#{File::SEPARATOR}"
        path.to_s.start_with?(prefix) ? path.to_s.delete_prefix(prefix) : path.to_s
      end
    end

    # Resolves a constant name to a Rigor::Type::Nominal (the *instance* type carrier). Consults the static
    # class registry first (cheap, hardcoded), then falls back to the RBS loader. Returns nil when the name
    # is unknown to both.
    #
    # NOTE: This is the construction helper for "an instance of class `Foo`". For "the class object `Foo`
    # itself" (the value of the constant), use {#singleton_for_name} instead.
    def nominal_for_name(name)
      registered = class_registry.nominal_for_name(name)
      return registered if registered

      class_known_in_rbs?(name) ? Type::Combinator.nominal_of(name.to_s) : nil
    end

    # Resolves a constant name to a Rigor::Type::Singleton (the *class object* carrier). The expression `Foo`
    # evaluates to the class object, whose RBS type is `singleton(Foo)` -- this method is the corresponding
    # Rigor construction helper.
    #
    # The lookup uses the same registry/RBS chain as {#nominal_for_name} so a class is either known to both
    # queries or to neither.
    def singleton_for_name(name)
      return nil unless class_known?(name)

      Type::Combinator.singleton_of(name.to_s)
    end

    # Slice A constant-value lookup. Returns the translated `Rigor::Type` for an RBS-declared **non-class**
    # constant (`Rigor::Analysis::FactStore::BUCKETS: Array[Symbol]`, `Rigor::Configuration::DEFAULT_PATH:
    # String`, ...) or `nil` when no RBS constant declaration covers `name`. This is the value-bearing
    # counterpart of {#singleton_for_name}, which only resolves names that name a class or module. Callers
    # that need to type a `Prism::ConstantReadNode`/ `Prism::ConstantPathNode` MUST consult
    # {#singleton_for_name} first and fall through to this query when the constant is not a class.
    def constant_for_name(name)
      return nil if rbs_loader.nil?

      # Pure function of `name` for this Environment's lifetime — the refinement table and the RBS constant
      # table are both fixed — so memoise across the lexical-candidate ladder's heavy name reuse.
      key = name.to_s
      @constant_type_cache.fetch(key) do
        Builtins::PredefinedConstantRefinements.lookup(key) ||
          rbs_loader.constant_type(key)
      end
    end

    # Issue #1362 — the translated type of the RBS declaration of the global variable `name` (`$stdout: IO` answers
    # `Nominal[IO]`), or nil when no signature declares it or the environment carries no RBS loader. With
    # `builtin: true` it answers only for a declaration in Ruby's own core or stdlib signatures, a global the
    # interpreter sets; a project's or a gem's declaration then answers nil.
    def global_for_name(name, builtin: false)
      return nil if rbs_loader.nil?
      return nil if builtin && !rbs_loader.core_or_stdlib_global?(name)

      rbs_loader.global_type(name)
    end

    # Returns true when the constant name is known to either the static registry or the RBS loader. Useful
    # for callers that only need a presence check without materialising a type carrier.
    def class_known?(name)
      return true if class_registry.nominal_for_name(name)
      return true if class_known_in_rbs?(name)

      # ADR-36 nested-class emission — a variant subclass the substrate synthesised (e.g. `Shape::Circle`
      # from a `variants do variant Circle, Float end` block) is a real class for resolution purposes even
      # though no RBS / source declares it.
      @synthetic_method_index&.knows_class?(name) || false
    end

    # ADR-15 Phase 2b — returns the loader's read-only, `Ractor.shareable?` query surface as a frozen
    # {Environment::Reflection}. Built lazily on first access; subsequent calls return the same instance.
    # Returns `nil` when the environment carries no RBS loader (test-only `Environment.new` without
    # `rbs_loader:`).
    def reflection
      @rbs_loader&.reflection
    end

    # Returns true when the RBS environment carries the named declaration as a Module (not a Class). Used by
    # the user-class fallback tier (`UserClassFallback`) to detect a module-mixin receiver (e.g. `PP::ObjectMixin`) so
    # the dispatcher can route unresolved method calls through the `Nominal[Object]` fallback — every
    # concrete includer of M honours Kernel / Object instance methods through its own ancestor chain.
    def rbs_module?(name)
      return false unless rbs_loader

      rbs_loader.rbs_module?(name)
    end

    # Whether RBS declares `name` with `class` itself: false for a module, a class alias or an unknown name.
    def rbs_declared_class?(name)
      return false unless rbs_loader

      rbs_loader.rbs_declared_class?(name)
    end

    # Issue #915 — the module names RBS puts in `name`'s SINGLETON ancestry, the declaration-side twin of
    # `Scope#singleton_extends_of`. `Inference::Narrowing` reads it the same one-directional way: presence
    # withholds a `Bot`, absence asserts nothing (a class the environment does not know answers `[]`).
    def singleton_extended_modules(name)
      return [] unless rbs_loader

      rbs_loader.singleton_extended_module_names(normalize_class_name(name))
    end

    # Compares two class/module names using analyzer-owned class data. Returns `:equal`, `:subclass`,
    # `:superclass`, `:disjoint`, or `:unknown`. The static registry handles built-ins cheaply; the RBS
    # loader handles project/stdlib classes without relying on host Ruby constants being loaded.
    def class_ordering(lhs, rhs)
      lhs = normalize_class_name(lhs)
      rhs = normalize_class_name(rhs)
      return :equal if lhs == rhs

      registry_result = class_registry.class_ordering(lhs, rhs)
      return registry_result unless registry_result == :unknown

      return :unknown unless rbs_loader

      rbs_loader.class_ordering(lhs, rhs)
    end

    private

    def class_known_in_rbs?(name)
      return false unless rbs_loader

      rbs_loader.class_known?(name)
    end

    # Allocates only when there is a prefix to strip: `String#delete_prefix` copies unconditionally, and
    # this runs once per class-registry / hierarchy probe (~320k times on the lib self-check).
    def normalize_class_name(name)
      name = name.to_s
      name.start_with?("::") ? name.delete_prefix("::") : name
    end

    # ADR-13 slice 3b — composes the per-run plugin-supplied {Rigor::TypeNode::ResolverChain} into a single
    # {Rigor::TypeNode::NameScope} that the RBS::Extended directive parser threads down to the
    # {Rigor::Builtins::ImportedRefinements::Resolver}. Returns `nil` when no plugin contributes a type-node
    # resolver so the parser short-circuits the chain consultation and behaves bit-for-bit like the v0.1.0 →
    # v0.1.3 default.
    def build_name_scope
      return nil if @plugin_registry.nil? || @plugin_registry.empty?

      resolvers = @plugin_registry.type_node_resolvers
      return nil if resolvers.empty?

      TypeNode::NameScope.new(
        resolver: TypeNode::ResolverChain.new(resolvers),
        class_context: nil,
        type_alias_table: {}
      )
    end
  end
end
