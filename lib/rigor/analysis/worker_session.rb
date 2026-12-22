# frozen_string_literal: true

require "prism"

require_relative "../environment"
require_relative "../project_environment"
require_relative "../scope"
require_relative "../cache/store"
require_relative "shadow_harness"
require_relative "../plugin"
require_relative "../source/project_parse"
require_relative "../rbs_extended/reporter"
require_relative "../reflection"
require_relative "../type/combinator"
require_relative "../inference/coverage_scanner"
require_relative "../effects/attribution"
require_relative "../effects/collector"
require_relative "../effects/envelope_index"
require_relative "../inference/scope_indexer"
require_relative "../inference/method_dispatcher/file_folding"
require_relative "check_rules"
require_relative "crash_signature"
require_relative "dependency_recorder"
require_relative "run_disclosure_credit"
require_relative "self_call_resolution_recorder"
require_relative "dependency_source_inference"
require_relative "diagnostic"
require_relative "erb_template_detector"
require_relative "parse_error_filter"
require_relative "template_units"
require_relative "runner/run_level_facts"

module Rigor
  module Analysis
    # ADR-15 Phase 4a — per-worker analysis substrate. [ADR-15](../../../docs/adr/15-ractor-concurrency.md) §
    # Phase 4 carves the Ractor-isolated worker pool into sub-phases; 4a/4b/4c all landed, but the Ractor
    # pool (4b) is blocked by Ruby Bug #22075 (UAF) — the active pool backend is fork (ADR-15 Amendment).
    # This class exists so the per-worker ownership boundary is testable independently of any pool
    # coordinator.
    #
    # The constructor takes only `Ractor.shareable?` inputs:
    #
    # - `configuration` — Phase 2a ({Rigor::Configuration} is `Ractor.shareable?`).
    # - `cache_store` — the fork backend passes the parent runner's pre-built Store (`cache_store:
    #   @cache_store` in PoolCoordinator); workers share it rather than building their own at `cache_root`.
    # - `plugin_blueprints` — Phase 3a (a list of `Plugin::Blueprint` is `Ractor.shareable?`).
    # - `explain` — a flag.
    # - `synthetic_method_index` / `project_patched_methods` / `project_scope_seed` — optional (default `nil`
    #   / `{}`). NOT `Ractor.shareable?` (the seed tables carry Prism def nodes), so the Ractor pool path
    #   leaves them unset; the fork backend (ADR-15 Amendment), which builds the session pre-fork on the
    #   parent, threads the runner's project-scan results through so per-file inference matches the
    #   sequential path exactly. `project_scope_seed` is `Runner#project_scope_seed_tables` — the cross-file
    #   discovery tables `seed_project_scope` applies to every per-file scope on the sequential path;
    #   without it a worker cannot resolve calls to methods defined in OTHER project files and emits
    #   `call.undefined-method` false positives the sequential path does not.
    #
    # Internally the session OWNS (and never shares):
    #
    # - {Rigor::Plugin::Services} bound to the per-worker Store.
    # - {Rigor::Plugin::Registry} materialised from the blueprints via {Rigor::Plugin::Registry.materialize};
    #   each plugin instance, with its mutable per-run accumulators (`@reachable_absurd_nodes`, `*_index`,
    #   …) lives entirely inside this session.
    # - {Rigor::RbsExtended::Reporter} + {Rigor::Analysis::DependencySourceInference::BoundaryCrossReporter}
    #   (Mutex-bearing; intentionally per-worker — the runner merges entries post-pool via
    #   {#drain_reporters}).
    # - {Rigor::Environment} threaded with the per-worker reporters so reporter writes from inference /
    #   dispatcher accumulate into the worker's own state.
    #
    # Plugin `prepare` runs ONCE at construction time so each worker is "warm" by the time `#analyze` is
    # first called. Any raise from `prepare` is captured into {#prepare_diagnostics} so the runner can
    # surface them alongside the per-file diagnostic stream.
    #
    # Equivalence contract (proven by spec): given identical `(configuration, cache_store,
    # plugin_blueprints)`, the multiset of diagnostics from `paths.flat_map { |p| session.analyze(p) }` plus
    # {#prepare_diagnostics} plus reporter drains MUST equal the corresponding subset of
    # {Rigor::Analysis::Runner#run}'s output (modulo severity-profile re-stamping, which the session leaves
    # to the caller because it is a per-run aggregate concern).
    class WorkerSession # rubocop:disable Metrics/ClassLength
      attr_reader :configuration, :cache_store, :services, :plugin_registry,
                  :dependency_source_index, :environment,
                  :rbs_extended_reporter, :boundary_cross_reporter,
                  :prepare_diagnostics

      # @param cache_store — persistent cache the session exposes to plugin-side
      #   producers and the RBS loader. Pass `nil` to disable caching.
      # @param plugin_blueprints — replay descriptors. Empty array yields a
      #   session with no plugin contributions.
      # @param explain — when true, `#analyze` additionally emits one `:info` `fallback` diagnostic
      #   per directly-unrecognised node, mirroring {Rigor::Analysis::Runner#explain_diagnostics}.
      def initialize(configuration:, cache_store: nil, # rubocop:disable Metrics/ParameterLists
                     plugin_blueprints: [], explain: false, buffer: nil,
                     synthetic_method_index: nil, project_patched_methods: nil,
                     project_scope_seed: {}, source_files: [], record_dependencies: false,
                     template_units: nil, locked_gems: nil, required_features: nil)
        @configuration = configuration
        @cache_store = cache_store
        @explain = explain
        @buffer = buffer
        @synthetic_method_index = synthetic_method_index
        @project_patched_methods = project_patched_methods
        @project_scope_seed = project_scope_seed || {}
        # ADR-46 — when set (the `--incremental` pool path), each `#analyze` is wrapped in a
        # `DependencyRecorder.record_for` so the worker captures the file's cross-file reads, and the records
        # are marshalled back to the coordinator ({#drain_dependencies}). Mirrors `Runner#analyze_file`. A
        # normal `--workers N` run leaves it false and pays nothing (the recorder's disabled fast path).
        @record_dependencies = record_dependencies
        @file_dependencies = {}
        # ADR-103 WD13 — effect collection, derived from the configuration exactly as `Runner` derives it,
        # so a worker and the parent agree without a flag to keep in sync. Records marshal back through
        # {#drain_effects}.
        @record_effects = configuration.effects_enabled?
        # ADR-103 WD6 / #385 — same table, derived the same way, for the same reason as `@record_effects`
        # above: a worker and the parent agree without a flag to keep in sync.
        @effect_attribution = Effects::Attribution.build(configuration.effects_attribution)
        @file_effects = {}
        # ADR-32 WD4 — full project file list (frozen) for env-build-time invocation of any
        # loaded plugin's `source_rbs_synthesizer` callable.
        @source_files = source_files
        # #392 — the run's template units, synthesised on the PARENT before the fork and inherited here as
        # frozen data. A worker analyses a unit from the same bytes the parent compiled, which is what makes
        # pooled and sequential agree about a file that does not exist on disk in the form being parsed.
        @template_units = template_units || TemplateUnits.empty
        # #1064 — the project's `Gemfile.lock` map, resolved by the PARENT. Bundler's lockfile parser reads
        # RubyGems module state a non-main Ractor may not touch, so a Ractor worker that resolved it here got
        # `Ractor::IsolationError` and an empty map — no gem `sig/` directories, no ADR-72 overlays. nil (the
        # fork backend and every other caller) resolves inside `Environment.for_project` exactly as before.
        # Issue #1700 — `required_features` is the coordinator's scan ({Runner::PoolCoordinator#required_features_for});
        # nil scans `source_files` inside `Environment.for_project`.
        @environment_inputs = { locked_gems: locked_gems, required_features: required_features }.freeze

        # NOTE: `Inference::MethodDispatcher::FileFolding.fold_platform_specific_paths` is process-global
        # state. Writing it from a non-main Ractor would raise `Ractor::IsolationError`, so the session does
        # NOT touch it — the CALLER (typically {Rigor::Analysis::Runner#run}) is responsible for setting it
        # on the main Ractor before spawning the pool. The substrate stays Ractor-safe by construction.
        @rbs_extended_reporter = RbsExtended::Reporter.new
        @boundary_cross_reporter = DependencySourceInference::BoundaryCrossReporter.new
        @source_rbs_synthesis_reporter = Plugin::SourceRbsSynthesisReporter.new
        @dependency_source_index = DependencySourceInference::Builder.build(configuration.dependencies)

        @services = Plugin::Services.new(
          reflection: Reflection,
          type: Type::Combinator,
          configuration: configuration,
          cache_store: cache_store,
          trust_policy: build_trust_policy
        )
        # Issue #4123 — a worker in a Ractor of its own inherits no parse target, so the session installs it here and
        # in {#analyze}.
        Source::ProjectParse.with_target(configuration.target_ruby) { load_project(plugin_blueprints) }
      end

      # The plugins, the environment built from them, and what their `#prepare` reported.
      def load_project(plugin_blueprints)
        @plugin_registry = Plugin::Registry.materialize(
          blueprints: plugin_blueprints, services: @services
        )
        @environment = Environment.for_project(
          libraries: @configuration.libraries,
          signature_paths: @configuration.signature_paths,
          cache_store: @cache_store,
          plugin_registry: @plugin_registry,
          dependency_source_index: @dependency_source_index,
          rbs_extended_reporter: @rbs_extended_reporter,
          boundary_cross_reporter: @boundary_cross_reporter,
          source_rbs_synthesis_reporter: @source_rbs_synthesis_reporter,
          **ProjectEnvironment.dependency_discovery_options(@configuration),
          synthetic_method_index: @synthetic_method_index,
          project_patched_methods: @project_patched_methods,
          source_files: @source_files,
          **@environment_inputs
        )
        @prepare_diagnostics = run_plugin_prepare.freeze
      end
      private :load_project

      # Equivalent of {Rigor::Analysis::Runner#analyze_file} + `plugin_emitted_diagnostics` +
      # `explain_diagnostics`. Returns a flat list of diagnostics for the file. Severity profile re-stamping
      # is intentionally NOT applied — that is a per-run aggregate concern handled by the caller. When
      # `record_dependencies:` was set, wraps the analysis in a {DependencyRecorder} window (ADR-46) so the
      # worker captures the file's cross-file reads for {#drain_dependencies}; the recorder's own disabled
      # fast path makes the unwrapped case free.
      def analyze(path)
        diagnostics = Source::ProjectParse.with_target(@configuration.target_ruby) { analyze_attributed(path) }
        return diagnostics unless Inference::MemoAudit.enabled?

        # ADR-129 WD5 (#2785) — the audit's mismatches this file raised, as `Runner#analyze_file` reports them.
        CrashSignature.with_swallowed(path, diagnostics, Inference::MemoAudit.drain)
      end

      def analyze_attributed(path)
        return analyze_with_effects(path) unless @record_dependencies

        diagnostics = nil
        reads = []
        record = nil
        # Issue #2020 — and the run-scoped rows it registered, as `Runner#analyze_file` keeps them.
        disclosures = RunDisclosureCredit.collect do
          record = Plugin::IoBoundary.attributing(reads) do
            DependencyRecorder.record_for(path) { diagnostics = analyze_with_effects(path) }
          end
        end
        @file_dependencies[path] = record
        # Issue #1553 — the plugin reads this file's analysis made, as `Runner#analyze_file` keeps them.
        (@analysis_reads ||= {})[path] = reads unless reads.empty?
        (@analysis_disclosures ||= {})[path] = disclosures unless disclosures.empty?
        diagnostics
      end

      # ADR-103 WD13 — the worker-side mirror of `Runner#analyze_with_effects`.
      def analyze_with_effects(path)
        return analyze_body(path) unless @record_effects

        entry = @template_units[path]
        diagnostics = nil
        collection = Effects::Collector.collect_for(
          path, attribution: @effect_attribution, envelopes: effect_envelope_index,
                plugin_facts: effect_plugin_facts, unit_key: entry&.unit_key,
                unit_owner: entry&.self_type
        ) do
          diagnostics = analyze_body(path)
        end
        @file_effects[path] = collection
        diagnostics
      end
      private :analyze_with_effects
      private :analyze_attributed

      # ADR-103 WD10 / #387 — the worker-side mirror of `Runner#effect_plugin_facts`. The superclass table
      # arrives with the coordinator's scope seed, so a worker resolves an `ActiveRecord::Base` row through
      # the same project ancestry the parent would have walked.
      def effect_plugin_facts
        @effect_plugin_facts ||= Effects::PluginFacts.build(
          @plugin_registry,
          superclasses: @project_scope_seed[:discovered_superclasses] || {},
          includes: @project_scope_seed[:discovered_includes] || {}
        )
      end
      private :effect_plugin_facts

      # ADR-103 WD6 / #386 — the worker-side mirror of `Runner#effect_envelope_index`. Derived from the
      # same configuration and the session's own environment, so a worker's `≤` lane is the one the
      # parent would have computed for the same file.
      def effect_envelope_index
        @effect_envelope_index ||= Effects::EnvelopeIndex.build(
          configuration: @configuration, environment: @environment, plugin_facts: effect_plugin_facts
        )
      end
      private :effect_envelope_index

      # The scope a file's analysis starts from: the project seed, with its template units.
      def seeded_scope(path)
        @template_units.seed(seed_project_scope(Scope.empty(environment: @environment, source_path: path)), path)
      end

      # The main pass over `root`, which the ADR-129 stage-3 shadow ({TypeOfMemo}) counts apart from the rule walk
      # that follows it. Returns `[index, self_call_misses]`: ADR-24 slice 4a — the unresolved implicit-self calls
      # are recorded during the typing pass ONLY (not `CheckRules`, whose own `type_of` queries would re-trigger
      # the choke-point), exactly as `Runner#analyze_file_body` records them (#3520). The recorder is installed
      # only when `call.self-undefined-method` can report, so a default run pays nothing; each file gets its own
      # accumulator, so one file's misses never reach another's diagnostics.
      def index_main_pass(path, root, scope)
        TypeOfMemo.begin_file
        index = nil
        index_pass = -> { index = Inference::ScopeIndexer.index(root, default_scope: scope, widen_clauses: true) }
        misses = []
        if self_undefined_rule_active?
          misses = SelfCallResolutionRecorder.record_for(path, &index_pass).calls
        else
          index_pass.call
        end
        TypeOfMemo.phase!(:rule)
        [index, misses]
      end

      # The gate `Runner#self_undefined_rule_active?` reads ({CheckRules::SelfUndefinedMethod.active?}), memoised
      # here for the same reason: the configuration is fixed for the session's life.
      def self_undefined_rule_active?
        return @self_undefined_rule_active unless @self_undefined_rule_active.nil?

        @self_undefined_rule_active = CheckRules::SelfUndefinedMethod.active?(@configuration)
      end
      private :self_undefined_rule_active?

      def analyze_body(path)
        parse_result = parse_source(path)
        parse_errors = ParseErrorFilter.errors(parse_result, @configuration.target_ruby)
        unless parse_errors.empty?
          return [] if ErbTemplateDetector.template?(parse_result)

          return parse_diagnostics(path, parse_errors)
        end

        root = parse_result.value
        Effects::Collector.record_root(root)
        scope = seeded_scope(path)
        index, self_call_misses = index_main_pass(path, root, scope)
        # ADR-53 B4 — built-in collectors + plugin node rules share one walk.
        node_collectors = built_in_collectors(path, index, root)
        node_results = node_rule_results_by_plugin(path, root, scope, node_collectors, index)
        diagnostics = built_in_diagnostics(path, parse_result, index, self_call_misses, node_collectors)
        plugin_rows = plugin_emitted_diagnostics(path, root, scope, node_results)
        diagnostics += CheckRules.filter_plugin_suppressed(plugin_rows, path: path, comments: parse_result.comments)
        diagnostics + explain_diagnostics(path, parse_result.value, scope)
      rescue Errno::ENOENT => e
        [analyzer_error(path, e.message)]
      rescue StandardError, SystemStackError => e
        [analyzer_error(path, CrashSignature.contained_message!(e, parse_result))]
      ensure
        TypeOfMemo.end_file
      end
      private :analyze_body

      # `CheckRules.diagnose` with the inputs `Runner#rule_and_plugin_diagnostics` passes, input for input.
      def built_in_diagnostics(path, parse_result, index, self_call_misses, node_collectors)
        CheckRules.diagnose(
          path: path,
          root: parse_result.value,
          scope_index: index,
          self_call_misses: self_call_misses,
          comments: parse_result.comments,
          disabled_rules: @configuration.disabled_rules,
          node_collectors: node_collectors,
          stated_runtime_ruby: @configuration.stated_runtime_ruby,
          inactive_rules: suppression_inactive_rules
        )
      end
      private :built_in_diagnostics

      # Issue #2545 — the same set the sequential runner passes ({Runner#suppression_inactive_rules}).
      def suppression_inactive_rules
        @suppression_inactive_rules ||= CheckRules::UnusedSuppression.inactive_rules(@configuration)
      end
      private :suppression_inactive_rules

      # The built-in collectors for one file; `plugin.api-surface`'s joins only when the rule can report.
      def built_in_collectors(path, index, root)
        CheckRules.build_node_collectors(
          path, index, root, plugin_api_surface: CheckRules::PluginApiSurface.active?(@configuration)
        )
      end
      private :built_in_collectors

      # Read-once snapshot of the per-worker reporters so the caller (the pool coordinator) can merge into a
      # single coordinator-side reporter. The reporters dedupe at write time, so a post-hoc
      # concat + de-dup at the entry-key level is sound.
      #
      # Issue #696 — `definition_build_failures` rides this channel rather than a coordinator-side snapshot,
      # and it has to. Under the pool the PARENT never analyses a file, so its loader never demands a
      # definition and never enters the failing build; a diagnostic wired off the parent's loader would
      # appear at `--workers=0` and vanish at `--workers=N`, which is the same "reports less depending on
      # how you ran it" defect the diagnostic exists to end. Draining it out of the workers is what makes
      # the two paths say the same thing. The payload is a list of plain tuples —
      # Marshal-clean for the fork backend and shareable for the Ractor one.
      #
      # Issue #784 — `hkt_scan_failure` rides the same channel for the same reason: the PARENT's own
      # Environment never demands `#hkt_registry` under the pool, so its slot is always nil, and draining it
      # out of the workers is the only way `--workers=N` says what `--workers=0` says.
      #
      # Issue #805 — the Marshal-clean requirement binds every stream here, not just the ones written for it.
      # The `RbsExtended::Reporter`'s unresolved / lossy-projection entries used to carry the `RBS::Location`
      # itself, and `Marshal.dump` on one raises `TypeError` (a C-extension object with no `_dump`), so a
      # project whose `sig/` produced a single such event killed each worker HERE — after its files were
      # analysed — and the run degraded to in-process re-analysis with a `pool-degraded` row. All three
      # streams now carry `(path, line, column)` primitives.
      #
      # ADR-116 WD3 (#1195) — both halves are declared rather than listed here: each reporter snapshots its
      # own streams ({Runner::RunLevelFacts::REPORTERS}), and the `:analysis` facts come from
      # {Runner::RunLevelFacts.drain}, the same read the coordinator makes of an environment it analysed on.
      # The facts are read first: their HKT demand (#784, made once per worker so a worker whose share of
      # files demanded nothing still reports the run's outcome) is what fills the hkt-directive stream (#785).
      # On a worker that analysed a file the demand is a memoised read; the fork backend never hands a worker
      # an empty slice, so no idle worker pays the env load.
      def drain_reporters
        facts = Runner::RunLevelFacts.drain(@environment)
        Runner::RunLevelFacts.snapshot_reporters(reporters).merge(facts)
      end

      # Issue #3513 — the reporter streams as they stand, without the `:analysis` facts {#drain_reporters} reads
      # (which would demand the HKT registry). The fork child reads it around each file to mark where that
      # file's entries begin ({Runner::ForkSlices.analyze}).
      def reporter_snapshot
        Runner::RunLevelFacts.snapshot_reporters(reporters)
      end

      # The per-worker reporter accumulators, by {Runner::RunLevelFacts::REPORTERS} key.
      def reporters
        { rbs_extended: @rbs_extended_reporter, boundary_cross: @boundary_cross_reporter,
          source_rbs_synthesis: @source_rbs_synthesis_reporter }
      end
      private :reporters

      # ADR-46 — the per-file {DependencyRecorder::Record}s captured by this session's `#analyze` calls (empty
      # unless `record_dependencies:` was set). Marshal-clean (Data of frozen Sets / String Hashes), so the
      # fork pool ships them back to the coordinator, which folds them into the runner's `file_dependencies`
      # exactly as the sequential recording path would.
      def drain_dependencies
        @file_dependencies
      end

      # Issue #1553 — the plugin reads ({Plugin::IoBoundary.attributing}) each `#analyze` call's file made (empty
      # unless `record_dependencies:` was set). The rows are value objects of frozen Strings, so they marshal back.
      def drain_analysis_reads
        @analysis_reads || {}
      end

      # Issue #2020 — the run-scoped rows each file's analysis registered, `{path => [record]}`; see
      # {RunDisclosureCredit}. Marshal-clean like {#drain_run_disclosures}.
      def drain_analysis_disclosures
        @analysis_disclosures || {}
      end

      # ADR-103 WD12 — the per-file {Effects::FileCollection}s this session collected (empty unless
      # collection is on — off only with a written `effects: false`). Marshal-clean by construction —
      # frozen Hashes of
      # Strings, `LabelSet`s of frozen Arrays, and `Data` edges — so the fork pool ships them back to the
      # coordinator, which folds them into the runner's collection exactly as the sequential path would.
      def drain_effects
        @file_effects
      end

      # Issue #1051 — the run-scoped disclosures ({Plugin::Base#disclose_once}) this session's plugin
      # instances registered, each tagged with the plugin id the coordinator de-duplicates by — including the
      # positioned batches of {Plugin::Base#emit_once} (#1060), which ride the same records. Marshal-clean
      # (frozen Hashes of Strings and Symbols, and frozen `Diagnostic` copies for a batch) so the fork pool
      # ships them back like the drains above;
      # a registration made on the PARENT during `#prepare` is already visible to the coordinator through
      # the pre-fork session, and one a worker makes while analysing its slice arrives through the payload.
      # Entries are not cleared — a drain is a read, and the parent session is drained again on the degrade
      # path.
      def drain_run_disclosures
        return [] if @plugin_registry.empty?

        @plugin_registry.plugins.flat_map do |plugin|
          plugin_id = safe_plugin_id(plugin)
          Array(plugin.run_disclosure_records).map { |record| record.merge(plugin_id: plugin_id) }
        rescue StandardError
          []
        end
      end

      # Issue #1900 — `{plugin id => refused-read count}` over `registry`'s boundaries right now: the baseline
      # a later drain subtracts, so it reports only the refusals made after the baseline was taken.
      def self.refusal_counts(registry)
        registry.plugins.to_h do |plugin|
          summary = begin
            plugin.io_boundary.refusal_summary
          rescue StandardError
            nil
          end
          [safe_plugin_id(plugin), summary ? summary[:count] : 0]
        end
      end

      def self.safe_plugin_id(plugin)
        plugin.manifest.id
      rescue StandardError
        plugin.class.to_s
      end

      # Issue #1900 — the {Plugin::IoBoundary} trust-policy refusals this session's plugin instances made
      # since the previous drain, one `{plugin_id:, count:, first_path:, nearest_root:}` per plugin that hit
      # any, in registry order. Unlike {#drain_run_disclosures} each drain reports only what is new — the
      # boundary keeps its running total and this session remembers how much of it was already reported —
      # because the coordinator SUMS the drains: a fork child inherits the parent's `#prepare` refusals,
      # and reporting them again would count them once per worker. `first_path` is the boundary's first
      # refusal overall, which is the delta's own first path whenever nothing was reported before it, and
      # the coordinator keeps the first-merged path otherwise. It is not baselined after `#init`, so a plugin
      # whose `#init` refuses differently here than on the coordinator registry can have this session's
      # `#init` path named. Marshal-clean and Ractor-copyable.
      def drain_trust_refusals
        return [] if @plugin_registry.empty?

        @plugin_registry.plugins.filter_map do |plugin|
          trust_refusal_delta(plugin)
        rescue StandardError
          nil
        end
      end

      private

      # Mirrors {Runner#seed_project_scope}: applies the cross-file pre-pass discovery tables the
      # constructor received (fork backend only — see the class comment) to a fresh per-file scope, so
      # worker-side inference resolves project-internal cross-file calls exactly like the sequential path.
      def seed_project_scope(scope)
        return scope if @project_scope_seed.empty?

        scope.with_discovery(scope.discovery.with(**@project_scope_seed))
      end

      # See {Runner#parse_source}. Same contract: if `@buffer` binds `path` to a physical file, read the
      # physical bytes but stamp the parse buffer's `filepath:` as the LOGICAL path so downstream
      # diagnostics carry the logical path.
      def parse_source(path)
        entry = @template_units[path]
        if entry
          return Prism.parse(entry.source, filepath: path, version: @configuration.target_ruby,
                                           scopes: @template_units.parse_scopes(path))
        end

        physical = @buffer ? @buffer.resolve(path) : path
        return Prism.parse_file(physical, version: @configuration.target_ruby) if physical == path

        Prism.parse(File.read(physical), filepath: path, version: @configuration.target_ruby)
      end

      # {Rigor::Plugin::TrustPolicy.for_configuration} is the single derivation `rigor check`, pooled
      # workers and `rigor unused`'s plugin roots share (#2586); configuration is already Ractor-shareable.
      def build_trust_policy
        Plugin::TrustPolicy.for_configuration(@configuration)
      end

      def run_plugin_prepare
        return [] if @plugin_registry.empty?

        # Issue #1900 — per plugin id, how much of its boundary's count is already reported. Starts at what
        # `#init` refused while the registry was materialised: `#init` runs on the coordinator-side registry
        # too, which reports those reads itself, so counting them here as well would double them.
        @reported_refusal_counts = self.class.refusal_counts(@plugin_registry)
        @plugin_registry.plugins.flat_map do |plugin|
          plugin.prepare(plugin.services)
          []
        rescue StandardError => e
          [plugin_prepare_error_diagnostic(plugin, e)]
        end
      end

      def plugin_prepare_error_diagnostic(plugin, error)
        plugin_id = safe_plugin_id(plugin)
        Diagnostic.new(
          path: @configuration.config_display_path,
          line: 1,
          column: 1,
          message: "plugin #{plugin_id.inspect} raised during prepare: " \
                   "#{error.class}: #{error.message}",
          severity: :error,
          rule: "runtime-error",
          source_family: :plugin_loader
        )
      end

      def plugin_emitted_diagnostics(path, root, scope, node_results)
        return [] if @plugin_registry.empty?

        @plugin_registry.plugins.flat_map do |plugin|
          collect_plugin_diagnostics(plugin, path, root, scope, node_results[plugin])
        end
      end

      # ADR-52 WD4 + ADR-53 B4 — single engine-owned walk per file drives both the plugin node rules
      # (bucketed per plugin in registry order, plugin-major emission) and the built-in node collectors
      # (`node_collectors`, populated in place). Runs even with no node-rule plugins so the collectors still
      # get driven (converged path).
      def node_rule_results_by_plugin(path, root, scope, node_collectors, scope_index)
        walk = @plugin_registry.node_rule_walk
        driver = node_collectors && CheckRules.node_collector_driver(node_collectors)
        return {}.compare_by_identity if walk.empty? && driver.nil?

        results = walk.diagnostics_for_file(
          path: path, scope: scope, root: root, collector_driver: driver
        )
        if ShadowHarness.enabled?
          CheckRules.shadow_verify_converged_collectors(path, root, scope_index, node_collectors)
        end
        results.each_with_object({}.compare_by_identity) do |result, by_plugin|
          by_plugin[result.plugin] = result
        end
      end

      def collect_plugin_diagnostics(plugin, path, root, scope, node_result)
        raw = Array(plugin.diagnostics_for_file(path: path, scope: scope, root: root))
        # A node-rule context/rule raise isolates the whole plugin's node-rule contribution, matching the
        # old combined per-plugin rescue (which discarded `diagnostics_for_file` output too).
        raise node_result.error if node_result&.error

        raw += node_result.diagnostics if node_result
        raw.map { |diagnostic| stamp_plugin_diagnostic(diagnostic, plugin.manifest.id) }
      rescue StandardError => e
        [plugin_runtime_error_diagnostic(path, plugin, e)]
      end

      def stamp_plugin_diagnostic(diagnostic, plugin_id)
        Diagnostic.new(
          path: diagnostic.path,
          line: diagnostic.line,
          column: diagnostic.column,
          message: diagnostic.message,
          severity: diagnostic.severity,
          rule: diagnostic.rule,
          source_family: "plugin.#{plugin_id}"
        )
      end

      def plugin_runtime_error_diagnostic(path, plugin, error)
        plugin_id = safe_plugin_id(plugin)
        Diagnostic.new(
          path: path,
          line: 1,
          column: 1,
          message: "plugin #{plugin_id.inspect} raised during diagnostics_for_file: " \
                   "#{error.class}: #{error.message}",
          severity: :error,
          rule: "runtime-error",
          source_family: :plugin_loader
        )
      end

      def trust_refusal_delta(plugin)
        summary = plugin.io_boundary.refusal_summary
        return nil if summary.nil?

        plugin_id = safe_plugin_id(plugin)
        delta = summary[:count] - @reported_refusal_counts.fetch(plugin_id, 0)
        return nil unless delta.positive?

        @reported_refusal_counts[plugin_id] = summary[:count]
        summary.merge(count: delta, plugin_id: plugin_id)
      end

      def safe_plugin_id(plugin)
        plugin.manifest.id
      rescue StandardError
        plugin.class.to_s
      end

      def explain_diagnostics(path, root, scope)
        return [] unless @explain

        result = Inference::CoverageScanner.new(scope: scope).scan(root)
        result.events.map { |event| explain_diagnostic(path, event) }
      end

      def explain_diagnostic(path, event)
        location = event.location
        line = location ? location.start_line : 1
        column = location ? location.start_column + 1 : 1
        Diagnostic.new(
          path: path,
          line: line,
          column: column,
          message: "fail-soft fallback at #{event.node_class}: #{event.inner_type.describe(:short)}",
          severity: :info,
          rule: "fallback"
        )
      end

      def parse_diagnostics(path, parse_errors)
        parse_errors.map do |error|
          location = error.location
          Diagnostic.new(
            path: path,
            line: location.start_line,
            column: location.start_column + 1,
            message: error.message,
            severity: :error
          )
        end
      end

      def analyzer_error(path, message)
        Diagnostic.new(path: path, line: 1, column: 1, message: message, severity: :error)
      end
    end
  end
end
