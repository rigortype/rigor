# frozen_string_literal: true

require_relative "../check_rules/rule_ids"
require_relative "../crash_signature"
require_relative "../diagnostic"
require_relative "../run_cache_key"
require_relative "../severity_stamp"
require_relative "../../source/project_parse"

module Rigor
  module Analysis
    class Runner
      # Builds and orders every project-level diagnostic stream the {Runner} surfaces: the pre-file
      # streams, the post-analysis streams, and the final severity stamp.
      #
      # Constraint: the relative order of every stream below is the diagnostic output contract — callers
      # MUST NOT reorder the concatenations the {Runner} drains.
      #
      # The collaborator holds the immutable per-run inputs; varying per-run state (plugin registry,
      # dependency-source index, snapshots) is read through injected reader procs so it never calls
      # back into the {Runner} and each read happens at the original inline point in the run.
      class DiagnosticAggregator # rubocop:disable Metrics/ClassLength
        # @param plugin_registry — reader returning the current {Plugin::Registry} (varies per run).
        # @param dependency_source_index — reader returning the current
        #   {DependencySourceInference::Index}.
        # @param pool_mode — reader returning the pool-mode flag.
        # @param cached_plugin_prepare_diagnostics — reader returning the prepare-diagnostic snapshot.
        # @param pre_eval_diagnostics_from_scanner — reader returning the pre-eval scanner diagnostics.
        # @param snapshots — the run's {RunSnapshots} store (ADR-116 WD3), read at row-build time:
        #   - `quarantined_signatures` — `[path, first_error_line]` pairs of skipped `signature_paths:` files;
        #   - `inline_rbs_dropped` (#3811) — `Environment::InlineRbsDrops.derive` `[name, reason, detail]` triples;
        #   - `signature_standdowns` (#610, #2422) — `[path, class, arities, file]` tuples, plus `:member` rows;
        #   - `vendored_standdowns` (#1713) — `Environment::RbsLoader#vendored_standdowns` entries;
        #   - `env_build_failure` — `[error_class, first_error_line, conflicting_buffer_names]`, or nil;
        #   - `definition_build_failures` (#696) — `[class, error, member, buffers, detail, mixins, message]`
        #     tuples (#997/#2440/#4147 extend slots), or nil;
        #   - `hkt_scan_failure` (#784) — `[error_class, first_line, frame_or_nil, stage]`, or nil (`:scan`
        #     or `:overlay` per #791 picks the row's wording).
        def initialize(configuration:, rbs_extended_reporter:, boundary_cross_reporter:, # rubocop:disable Metrics/ParameterLists
                       source_rbs_synthesis_reporter:, plugin_registry:, dependency_source_index:,
                       pool_mode:, cached_plugin_prepare_diagnostics:,
                       pre_eval_diagnostics_from_scanner:, snapshots:, pooled_run_disclosures: -> { [] },
                       served_run_disclosures: -> { [] }, pooled_trust_refusals: -> { [] })
          @configuration = configuration
          @rbs_extended_reporter = rbs_extended_reporter
          @boundary_cross_reporter = boundary_cross_reporter
          @source_rbs_synthesis_reporter = source_rbs_synthesis_reporter
          @plugin_registry_reader = plugin_registry
          @dependency_source_index_reader = dependency_source_index
          @pool_mode_reader = pool_mode
          @cached_plugin_prepare_diagnostics_reader = cached_plugin_prepare_diagnostics
          @pre_eval_diagnostics_from_scanner_reader = pre_eval_diagnostics_from_scanner
          @snapshots = snapshots
          # Issue #1051 — reader for the pool coordinator's de-duplicated run-scoped disclosure table.
          # Empty on a sequential run, where `plugin_registry`'s own instances are the ones that registered.
          @pooled_run_disclosures_reader = pooled_run_disclosures
          # Issue #2020 — reader for the rows an incremental recheck replays for the files it served unanalysed.
          @served_run_disclosures_reader = served_run_disclosures
          # Issue #1900 — reader for the pool coordinator's summed trust-refusal table. Empty on a
          # sequential run, where `plugin_registry`'s own boundaries made every read.
          @pooled_trust_refusals_reader = pooled_trust_refusals
        end

        # ADR-116 WD3 — every post-analysis run-level row, in the contract order {RunLevelFacts.row_builders}
        # declares: the `rbs.coverage.*` build-failure ladder widest consequence first, its `:info` notices,
        # the conformance rows, the reporter streams, then the plugin run disclosures and the trust-refusal
        # envelope, read last so every per-file plugin call has recorded its refusals.
        def run_level_diagnostics
          RunLevelFacts.row_builders.flat_map { |builder| public_send(builder) }
        end

        # Pre-file diagnostic streams that fire once per run rather than per analyzed file: plugin load /
        # prepare envelopes, the ADR-10 dependency-source resolution surface, and the `expand_paths` errors
        # for `paths:` entries that don't exist or aren't `.rb`. Aggregated here so `#run` stays under the
        # ABC budget.
        #
        # ADR-15 Phase 4b — `plugin_prepare_diagnostics` runs on the coordinator's plugin registry under
        # sequential mode; under pool mode each worker re-runs `prepare` against its own plugin instances,
        # so the pool path drains the first worker's prepare-diagnostic snapshot into the aggregated
        # diagnostic stream instead (see {PoolCoordinator#analyze_files_in_pool}). Skipping the coordinator
        # prepare in pool mode avoids double-running `#prepare` against the coordinator-side plugin instances
        # (which the pool path never consults for per-file analysis).
        def pre_file_diagnostics(expansion)
          # ADR-18 slice 3 — prepare diagnostics are captured earlier in #run (before the synthetic-method
          # scanner) so cross-plugin facts are available to the scanner. We re-surface the captured
          # diagnostics here so the existing pre_file_diagnostics ordering is preserved.
          prepare = pool_mode? ? [] : cached_plugin_prepare_diagnostics
          plugin_load_diagnostics +
            prepare +
            pre_eval_diagnostics +
            dependency_source_diagnostics +
            dependency_source_budget_diagnostics +
            dependency_source_config_conflict_diagnostics +
            rbs_coverage_diagnostics +
            rbs_collection_setup_hint_diagnostics +
            rbs_inline_annotation_hint_diagnostics(expansion) +
            expansion.fetch(:errors)
        end

        # ADR-17 slice 1 (`:error`, not `:warning`) — a missing `pre_eval:` path is a configuration
        # mistake the user must fix before analysis is meaningful. Slice 2 merges the `:warning`
        # `pre-eval.parse-error` stream from the pre-pass scanner through the same pipeline.
        def pre_eval_diagnostics
          not_found = @configuration.pre_eval.filter_map do |path|
            next if File.file?(path)

            Diagnostic.new(
              path: @configuration.config_display_path, line: 1, column: 1,
              message: "pre_eval entry not found: #{path.inspect}. " \
                       "Pre-evaluation requires the file to exist on disk; remove the entry " \
                       "or create the file before re-running analysis.",
              severity: :error,
              rule: "pre-eval.file-not-found",
              source_family: :builtin
            )
          end
          scanned = Array(pre_eval_diagnostics_from_scanner).map { |hash| diagnostic_from_hash(hash) }
          suppress_pre_eval(not_found + scanned)
        end

        # Suppression for the `pre-eval.*` rows: the positioned file's `# rigor:disable` comments (a
        # `pre_eval:` file need not be under `paths:`, so they are read here) plus the `disable:` list.
        # Stream order is the output contract, so survivors are picked out of the original sequence.
        def suppress_pre_eval(diagnostics)
          kept = diagnostics.group_by(&:path).flat_map do |path, group|
            CheckRules.filter_suppressed(
              group, comments: pre_eval_comments(path), disabled_rules: @configuration.disabled_rules
            )
          end
          kept_ids = kept.to_set(&:object_id)
          diagnostics.select { |diagnostic| kept_ids.include?(diagnostic.object_id) }
        end

        def pre_eval_comments(path)
          return [].freeze unless File.file?(path) && !path.end_with?(".rbs", ".yml", ".yaml")

          Source::ProjectParse.parse_file(path).comments
        rescue StandardError
          [].freeze
        end

        def diagnostic_from_hash(hash)
          Diagnostic.new(
            path: hash.fetch(:path), line: hash.fetch(:line), column: hash.fetch(:column),
            message: hash.fetch(:message), severity: hash.fetch(:severity),
            rule: hash.fetch(:rule), source_family: :builtin
          )
        end

        def plugin_load_diagnostics
          plugin_registry.load_errors.map do |error|
            Diagnostic.new(
              path: @configuration.config_display_path,
              line: 1,
              column: 1,
              message: plugin_load_error_message(error),
              severity: :error,
              rule: "load-error",
              source_family: :plugin_loader
            )
          end
        end

        # #194 slice 1 — when the require SUCCEEDED but configuration / instantiation then failed, the loader
        # stamps the resolved file on the error; naming it here turns an engine↔plugin version skew (a stale
        # installed `rigortype` gem shadowing a checkout's bundled plugin) into a one-line diagnosis. A
        # require that failed outright carries no resolved path and keeps its original message.
        def plugin_load_error_message(error)
          return error.message if error.resolved_path.nil?

          "#{error.message} (loaded from #{error.resolved_path})"
        end

        # ADR-10 § "Diagnostic prefix family" — surfaces gems listed in `dependencies.source_inference`
        # that RubyGems could not resolve. The run continues; the gem simply contributes nothing this
        # session, mirroring the plugin-load error envelope. Authored `:warning` because an unresolvable
        # gem usually means a typo or a missing `bundle install` rather than a project-blocking problem; the
        # severity profile still re-stamps it.
        def dependency_source_diagnostics
          dependency_source_index.unresolvable.map do |entry|
            Diagnostic.new(
              path: @configuration.config_display_path,
              line: 1,
              column: 1,
              message: "dependencies.source_inference[].gem #{entry.gem_name.inspect} could not be " \
                       "resolved (#{entry.reason}); skipping",
              severity: :warning,
              rule: "dynamic.dependency-source.gem-not-found",
              source_family: :builtin
            )
          end
        end

        # ADR-10 § "Public-API drift surface" — surfaces `Configuration::Dependencies` warnings
        # accumulated during `from_h` deduplication of the `includes:`-chain source_inference array. Each
        # warning describes a per-gem mode conflict that the merge resolved right-wins; the user sees one
        # diagnostic per conflict. `:warning` matches the user's "warn but don't block" preference per the
        # design discussion.
        def dependency_source_config_conflict_diagnostics
          @configuration.dependencies.warnings.map do |message|
            Diagnostic.new(
              path: @configuration.config_display_path,
              line: 1,
              column: 1,
              message: message,
              severity: :warning,
              rule: "dynamic.dependency-source.config-conflict",
              source_family: :builtin
            )
          end
        end

        # ADR-10 slice 4 — one `:warning` per gem whose Walker run hit `dependencies.budget_per_gem`.
        # Harvesting stops; the diagnostic names the gem and its three remediations.
        def dependency_source_budget_diagnostics
          budget = @configuration.dependencies.budget_per_gem
          dependency_source_index.budget_exceeded.map do |gem_name|
            Diagnostic.new(
              path: @configuration.config_display_path,
              line: 1,
              column: 1,
              message: "dependencies.source_inference[].gem #{gem_name.inspect} exceeded the per-gem " \
                       "catalog cap (#{budget} method definitions); the remaining methods fall back " \
                       "to the existing RBS-or-Dynamic[top] boundary. Ship RBS for the gem, set " \
                       "`mode: when_missing` instead of `full`, or de-list the gem.",
              severity: :warning,
              rule: "dynamic.dependency-source.budget-exceeded",
              source_family: :builtin
            )
          end
        end

        # O4 Layer 3 slice 3 — graceful-degradation coverage report. When the project has a `Gemfile.lock`
        # (slice 1) and one or more locked gems are not covered by ANY of the four RBS resolution paths
        # (the resolved library list — `DEFAULT_LIBRARIES` + `libraries:` + the collection lockfile's stdlib
        # entries, `data/vendored_gem_sigs/`, slice-1 bundle-shipped `sig/`, slice-2
        # `rbs_collection.lock.yaml`), emit a single `:info` diagnostic summarising the uncovered set so the
        # user can act on it (run `rbs collection install`, opt the gem into `dependencies.source_inference:`,
        # or accept the `Dynamic[T]` fallback).
        #
        # Suppressed when the lockfile is empty, when every gem is covered, or when slice 1's
        # `bundler.lockfile` discovery returned nothing (no lockfile to read).
        def rbs_coverage_diagnostics
          locked = Environment::LockfileResolver.locked_gems(
            lockfile_path: @configuration.bundler_lockfile,
            project_root: Dir.pwd,
            auto_detect: @configuration.bundler_auto_detect
          )
          # Issue #2441 — the project's own path gems are not dependencies missing RBS; the environment skips
          # their collection copy, so the same set leaves the report here.
          locked = locked.except(*project_own_gem_names(locked))
          return [] if locked.empty?

          bundle_sig_paths = Environment::BundleSigDiscovery.discover(
            bundle_path: @configuration.bundler_bundle_path,
            project_root: Dir.pwd,
            auto_detect: @configuration.bundler_auto_detect,
            locked_gems: locked
          )
          collection_paths = Environment::RbsCollectionDiscovery.discover(
            lockfile_path: @configuration.rbs_collection_lockfile,
            project_root: Dir.pwd,
            auto_detect: @configuration.rbs_collection_auto_detect
          )
          rows = Environment::RbsCoverageReport.classify(
            locked_gems: locked,
            default_libraries: resolved_default_libraries,
            bundle_sig_paths: bundle_sig_paths,
            rbs_collection_paths: collection_paths
          )
          missing = Environment::RbsCoverageReport.missing(rows)
          return [] if missing.empty?

          [build_rbs_coverage_missing_diagnostic(missing)]
        end

        # Issue #3030 — one `:info` when the run found no `rbs_collection.lock.yaml` but the directory looks set up for
        # one ({Environment::RbsCollectionDiscovery.missing_lockfile_hint}): the dependency RBS a collection would
        # load is absent, and Rigor does not resolve it from `manifest.yaml` or a gemspec itself.
        def rbs_collection_setup_hint_diagnostics
          # The run-result key and the `--incremental` fingerprint carry the same answer ({RunCacheKey}).
          hint = RunCacheKey.collection_setup_hint(@configuration)
          return [] if hint.nil?

          [build_rbs_collection_setup_hint_diagnostic(hint)]
        end

        RBS_COLLECTION_SETUP_STEPS = {
          collection_test_dir: "This looks like a gem_rbs_collection test directory: run the collection's " \
                               "`bin/test` setup for this gem first (it writes the lockfile and " \
                               "`.gem_rbs_collection/`), then run Rigor here again.",
          collection_config: "An `rbs_collection.yaml` is here: run `rbs collection install` to write the " \
                             "lockfile, then run Rigor again."
        }.freeze
        private_constant :RBS_COLLECTION_SETUP_STEPS

        def build_rbs_collection_setup_hint_diagnostic(hint)
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "No `rbs_collection.lock.yaml` was found, so no `rbs collection` RBS was loaded: the signatures " \
                     "of this directory's gem dependencies are absent and calls into them read `Dynamic[top]`. " \
                     "#{RBS_COLLECTION_SETUP_STEPS.fetch(hint)}",
            severity: :info,
            rule: "rbs.coverage.collection-not-installed",
            source_family: :builtin
          )
        end

        # Issue #2962 — the library list is {Environment::BaseLibraries.resolve}'s, the same merge
        # `Environment.for_project` loads, so a gem covered through `libraries:` or a lockfile stdlib
        # entry is not reported missing. Only the names the environment loads count ({LibraryProbe.loadable}): a
        # locked gem named there that RBS has no library for is still missing.
        def resolved_default_libraries
          resolved = Environment::BaseLibraries.resolve(
            @configuration.libraries,
            rbs_collection_lockfile: @configuration.rbs_collection_lockfile,
            rbs_collection_auto_detect: @configuration.rbs_collection_auto_detect,
            root: Dir.pwd
          )
          LibraryProbe.loadable(resolved)
        end
        private :resolved_default_libraries

        # Issue #2441 — the same project-own set `Environment.for_project` skips the collection copy of.
        def project_own_gem_names(locked)
          Environment::ProjectPathGems.names(
            locked,
            paths: @configuration.paths, root: Dir.pwd,
            exclude_patterns: @configuration.exclude_patterns, exclude_base: @configuration.exclude_base
          )
        end
        private :project_own_gem_names

        # ADR-93 WD3 — the standalone residual, narrowed by ADR-141 WD5 to an `rbs` older than 4.1.0 without the
        # `rbs-inline` gem: no inline-RBS reader is available, so the spec's "annotations are official type
        # sources whenever present" cannot be satisfied and the annotated code reads `Dynamic[top]`. When no
        # reader is available AND the project actually carries annotation-shaped comments, emit one `:info`
        # routing the user to one. Suppressed whenever a reader is available (auto-wire or an explicit
        # `plugins:` entry then handles it — including the deliberate `enabled: false` opt-out, which resolves
        # and so is never nagged) or an `rbs-inline` plugin is already active for another reason.
        def rbs_inline_annotation_hint_diagnostics(expansion)
          return [] if Configuration.rbs_inline_library_resolvable?
          return [] if rbs_inline_plugin_active?

          first = expansion.fetch(:files).find { |path| file_carries_inline_annotation?(path) }
          return [] unless first

          [build_rbs_inline_unsynthesized_diagnostic(first)]
        end

        def rbs_inline_plugin_active?
          plugin_registry.plugins.any? { |plugin| plugin.manifest.id == "rbs-inline" }
        end

        # A deliberately coarse routing scan — NOT the upstream annotation grammar, which is exactly what is
        # unavailable here (that is the whole condition). It keys on `# @rbs` and `# @extrbs`, and on a `#:`
        # comment immediately followed by the start of an RBS type (`(`, `[`, `{`, `?`, a `Constant`, or an
        # RBS lowercase base type), and never on an RDoc directive (`#:nodoc:` and friends read as a bare
        # lowercase word closed by a colon), so a project with no real annotations stays silent. Reads the
        # file directly (the analysis buffer is not threaded here) and early-exits on the first hit; this runs
        # at most once per run and only in the library-absent standalone case, so the extra read is bounded.
        INLINE_ANNOTATION_SHAPE = /
          (?:^|\s)\#\s*@(?:rbs\b|extrbs\s)
          |
          (?:^|\s)\#:[ \t]*(?:[\[({?A-Z]|(?:bool|void|nil|untyped|top|bot|self|instance|class)\b)
        /x
        private_constant :INLINE_ANNOTATION_SHAPE

        def file_carries_inline_annotation?(path)
          File.foreach(path) do |line|
            return true if INLINE_ANNOTATION_SHAPE.match?(line)
          end
          false
        rescue StandardError
          false
        end

        def build_rbs_inline_unsynthesized_diagnostic(sample_path)
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "Inline RBS annotations (`# @rbs …`, `#: <type>`, `# @extrbs …`) are present in your project " \
                     "(e.g. #{relative_signature_path(sample_path)}), but Rigor cannot read them, so the annotated " \
                     "code stays `Dynamic[top]` — this run is quieter than your annotations intend, not cleaner. " \
                     "Rigor runs on `rbs` #{::RBS::VERSION}, and the built-in reader needs 4.1.0 or newer. Ruby " \
                     "bundles an `rbs` of its own, which installing or upgrading Rigor does not replace. Run " \
                     "`gem install rbs` with the Ruby that runs Rigor, or add `gem \"rbs\", \">= 4.1\"` to the " \
                     "Gemfile that pins Rigor; the `rbs-inline` gem also works, on an older `rbs` too " \
                     "(ADR-93, ADR-141).",
            severity: :info,
            rule: "rbs.coverage.inline-annotations-unsynthesized",
            source_family: :builtin
          )
        end

        # An unparseable or declaration-colliding `.rbs` under `signature_paths:` is QUARANTINED so the
        # rest of the env survives (PR #50; #777 extends this to collisions against bundled RBS) — the types
        # it declares are silently absent and the run gets *quieter*, not louder. The stderr banner never
        # reached CI, so this puts it in the diagnostic stream where every channel sees it.
        #
        # Authored `:warning`, not `:error`: a green build must not turn red on upgrade (ADR-79 keeps Rigor
        # faithful to the project's `rbs`, so a version bump CAN newly reject a file). ADR-50 WD3 routes
        # outright rejection through the `reject-unparseable-signatures` bleeding-edge overlay.
        def rbs_quarantined_signature_diagnostics
          quarantined = @snapshots[:quarantined_signatures]
          return [] if quarantined.empty?

          [build_rbs_quarantined_signature_diagnostic(quarantined)]
        end

        # Issue #3811 — the inline-RBS twin of {#rbs_quarantined_signature_diagnostics}: a dropped annotation
        # reads as one that never existed. Its own rule, not `quarantined-signature` — these are virtual
        # sources a `reader:` rendered from a `.rb` file. Authored `:warning`, for the quarantine's reason.
        def rbs_inline_dropped_diagnostics
          dropped = @snapshots[:inline_rbs_dropped]
          return [] if dropped.empty?

          [build_rbs_inline_dropped_diagnostic(dropped)]
        end

        # The twin of {#rbs_quarantined_signature_diagnostics}, one tier louder: a total build failure —
        # typically a `signature_paths:` entry redeclaring what bundled RBS already ships — collapses the
        # WHOLE env to nil, so the run comes back EMPTY, which reads as clean. This puts it in the
        # diagnostic stream so every channel sees it, naming the conflicting files off the error's `#decls`.
        #
        # Authored `:warning`, not `:error`, for the same reason as its quarantine twin (AGENTS.md § FP
        # discipline); the `reject-unparseable-signatures` bleeding-edge feature promotes it on opt-in.
        def rbs_environment_build_failed_diagnostics
          failure = @snapshots[:env_build_failure]
          return [] if failure.nil?

          [build_rbs_environment_build_failed_diagnostic(failure)]
        end

        # Issue #696 — the third rung of the same ladder by consequence: a QUARANTINED file removes what one
        # FILE declared, this removes what one CLASS declared, an ENV-BUILD failure removes everything. The
        # class stays KNOWN with no method surface, so every call on it reads `Dynamic[top]` and the run is
        # quieter, not cleaner.
        #
        # Declined: dropping the class to genuinely-unknown instead. That is no louder, changes
        # `Dynamic[top]` semantics for every `class_known?` consulter, and would need a new "known but
        # unbuildable" state. The failure is made REPORTABLE; the class is not made invisible.
        #
        # Authored `:warning`, not `:error`, for the same reason as both neighbours (ADR-5 / AGENTS.md § FP
        # discipline); the `reject-unparseable-signatures` bleeding-edge feature promotes it to `:error`.
        def rbs_definition_build_failed_diagnostics
          failures = @snapshots[:definition_build_failures]
          return [] if failures.nil? || failures.empty?

          [build_rbs_definition_build_failed_diagnostic(failures)]
        end

        # Issue #784 — the fourth rung, narrowest consequence: one of the two builds behind
        # `Environment#hkt_registry` raised, so analysis proceeds over the PRE-scan registry and the alias
        # reads its bound (`Dynamic[top]`) instead. Nothing else this run reports is affected — no class
        # loses its method surface, no file is skipped — which is why this sits LAST on the ladder.
        def rbs_hkt_scan_failed_diagnostics
          failure = @snapshots[:hkt_scan_failure]
          return [] if failure.nil?

          [build_rbs_hkt_scan_failed_diagnostic(failure)]
        end

        # Robustness uplift companion (ADR-5) — when the project's `signature_paths:` RBS declared
        # qualified names without their enclosing namespace, `RbsLoader` synthesizes the missing `module`s
        # so the otherwise-inert signatures resolve. Surface a single `:info` diagnostic naming them so the
        # user knows their sig set is malformed (`rbs validate` rejects it) and can fix it at the source.
        # Authored `:info`: the analysis already succeeded; this is advisory, never a gate. Empty for a
        # well-formed sig set.
        def rbs_synthesized_namespace_diagnostics
          synthesized = @snapshots[:synthesized_namespaces]
          return [] if synthesized.nil? || synthesized.empty?

          [build_rbs_synthesized_namespace_diagnostic(synthesized)]
        end

        # Issue #610 — the outcome that AVOIDED `rbs.coverage.definition-build-failed`'s rung: a signature
        # file a loaded plugin contributes re-declared a class another loaded source (typically an `rbs
        # collection install`) already declares at a DIFFERENT generic arity, so the plugin's file stood
        # down rather than fail the class's definition build. One `:info` per file: the user is told what
        # typing they are not getting and why, and — unlike the quarantine row this file used to be
        # misreported as — is not sent to remove a declaration the plugin owns.
        def rbs_plugin_signature_stood_down_diagnostics
          standdowns = @snapshots[:signature_standdowns]
          return [] if standdowns.nil? || standdowns.empty?

          members, files = standdowns.partition { |entry| entry[5] == :member }
          files.map { |entry| build_rbs_plugin_signature_stood_down_diagnostic(entry) } +
            members.group_by(&:first).map { |path, rows| build_rbs_plugin_member_stood_down_diagnostic(path, rows) }
        end

        # Issue #1713 — the other outcome that avoided a definition-build failure: a required-feature-gated
        # vendored directory (`data/vendored_gem_sigs/prime/`) left out what another signature source already
        # declares — a member, a whole type, or, when nothing narrower built, the directory. One `:info` per
        # directory, naming the declarations that stood down and the files that displaced them.
        def rbs_vendored_signature_stood_down_diagnostics
          standdowns = @snapshots[:vendored_standdowns]
          return [] if standdowns.nil? || standdowns.empty?

          standdowns.map { |entry| build_rbs_vendored_signature_stood_down_diagnostic(entry) }
        end

        # The `:info` notices that close the `rbs.coverage.*` ladder, in this order: the namespace synthesis
        # first, then the stand-downs (#610, #1713) — the outcomes that AVOIDED a definition-build failure and so
        # the quietest rows on it. One method so the runner's assembly reads them as one slot.
        def rbs_coverage_notice_diagnostics
          rbs_synthesized_namespace_diagnostics + rbs_plugin_signature_stood_down_diagnostics +
            rbs_vendored_signature_stood_down_diagnostics
        end

        # Maps the per-run `rigor:v1:conforms-to` scan results into diagnostics (spec: `rbs-extended.md` §
        # "Explicit conformance directive"). A class that declares `conforms-to _Interface` but is missing
        # a required interface method surfaces as `rbs_extended.unsatisfied-conformance`; an unresolvable
        # interface name surfaces as `dynamic.rbs-extended.unresolved` `:info` (the same fail-soft channel
        # the other directive parsers use). Empty for a project with no directive or a well-formed
        # conformance; every analysis path, pooled or degraded, takes the snapshot `synthesized_namespaces`
        # comes from.
        def conforms_to_diagnostics
          results = @snapshots[:conformance_results]
          return [] if results.nil? || results.empty?

          results.map { |record| build_conformance_diagnostic(record) }
        end

        def build_conformance_diagnostic(record)
          case record
          when RbsExtended::ConformanceChecker::Unsatisfied
            build_unsatisfied_conformance_diagnostic(record)
          when RbsExtended::ConformanceChecker::IncompatibleSignature
            build_incompatible_signature_diagnostic(record)
          else # UnresolvedInterface
            build_unresolved_conformance_diagnostic(record)
          end
        end

        # Issue #928 — `:warning`, not the `:info` the other `dynamic.rbs-extended.unresolved` producers
        # stamp. Those report that an inference fell back; this one reports that an assertion the author
        # deliberately wrote is checking NOTHING, and the whole point of `conforms-to` is to be checked. It
        # is not unsolicited either: only a project that wrote the directive can see it. Now that the
        # capability-role catalog ships, the remaining way to reach this row is a name that does not exist.
        def build_unresolved_conformance_diagnostic(record)
          path, line, column = location_fields(record.location)
          Diagnostic.new(
            path: path, line: line, column: column,
            message: "`#{record.class_name}` declares `conforms-to #{record.interface_name}` but " \
                     "interface `#{record.interface_name}` is not loaded. Check for a typo or add " \
                     "the `sig`/library that declares it to the RBS load path.",
            severity: :warning,
            rule: "dynamic.rbs-extended.unresolved",
            source_family: :builtin
          )
        end

        def build_unsatisfied_conformance_diagnostic(record)
          path, line, column = location_fields(record.location)
          Diagnostic.new(
            path: path, line: line, column: column,
            message: "`#{record.class_name}` declares `conforms-to #{record.interface_name}` " \
                     "but does not provide #{pluralize_methods(record.missing_methods)}: " \
                     "#{record.missing_methods.map { |m| "`##{m}`" }.join(', ')}. Implement the " \
                     "missing method(s) or remove the directive.",
            severity: :warning,
            rule: "rbs_extended.unsatisfied-conformance",
            source_family: :builtin
          )
        end

        def build_incompatible_signature_diagnostic(record)
          path, line, column = location_fields(record.location)
          Diagnostic.new(
            path: path, line: line, column: column,
            message: "`#{record.class_name}##{record.method_name}` does not satisfy " \
                     "`conforms-to #{record.interface_name}`: #{record.detail}. Adjust the " \
                     "signature to a subtype of the interface contract.",
            severity: :warning,
            rule: "rbs_extended.unsatisfied-conformance",
            source_family: :builtin,
            method_name: record.method_name
          )
        end

        def pluralize_methods(methods)
          methods.size == 1 ? "required method" : "#{methods.size} required methods"
        end

        def build_rbs_quarantined_signature_diagnostic(quarantined)
          sample_size = 5
          sample = quarantined.first(sample_size).map { |path, _first_line| relative_signature_path(path) }
          suffix = quarantined.size > sample_size ? ", and #{quarantined.size - sample_size} more" : ""
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "#{quarantined.size} project RBS file(s) (under `signature_paths:` or the auto-discovered " \
                     "`sig/`) were SKIPPED (unparseable, or duplicated against bundled RBS): " \
                     "#{sample.join(', ')}#{suffix}. " \
                     "The rest of your RBS environment still loaded, but the types those files declare " \
                     "are absent — calls into them read `Dynamic[top]`, so this run is quieter than it " \
                     "should be, not cleaner. Fix the parse error(s) or remove the conflicting " \
                     "declaration(s) (`rbs validate`) to restore that coverage.",
            severity: :warning,
            rule: "rbs.coverage.quarantined-signature",
            source_family: :builtin
          )
        end

        def build_rbs_inline_dropped_diagnostic(dropped)
          files = dropped.map { |name, _reason, _detail| name }.uniq.size
          sample = dropped.first(5).map do |name, reason, detail|
            Environment::InlineRbsDrops.line_for(name, reason, detail)
          end
          suffix = dropped.size > 5 ? ", and #{dropped.size - 5} more" : ""
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "#{files} inline-RBS source(s) were DROPPED, so the annotations they carried do not bind: " \
                     "#{sample.join('; ')}#{suffix}. A source whose rendered RBS does not parse is skipped " \
                     "whole; a source that collides loses only the declarations listed, and the other " \
                     "declaration wins. Calls that depend on a lost declaration read `Dynamic[top]`, so this " \
                     "run is quieter than it should be, not cleaner. Fix the annotation the reader could not " \
                     "render, or remove the duplicate declaration, to restore them.",
            severity: :warning,
            rule: "rbs.coverage.inline-rbs-dropped",
            source_family: :builtin,
            source_count: files
          )
        end

        def build_rbs_environment_build_failed_diagnostic(failure)
          error_class, first_line, buffers = failure
          sample_size = 5
          files = Array(buffers).map { |name| relative_signature_path(name.to_s) }
          sample = files.first(sample_size)
          suffix = files.size > sample_size ? ", and #{files.size - sample_size} more" : ""
          conflicts = sample.empty? ? "" : " Conflicting signature file(s): #{sample.join(', ')}#{suffix}."
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "The RBS environment failed to build (#{error_class}): #{first_line}.#{conflicts} " \
                     "A `signature_paths:` entry typically redeclares a constant or class that Rigor's " \
                     "bundled RBS already ships, which collapses the WHOLE environment to nil — every " \
                     "type-of query then reads `Dynamic[top]` and most diagnostics stop firing, so this " \
                     "run is EMPTY rather than clean. Remove the conflicting declaration from your `sig/` " \
                     "(`rbs validate`) to restore type coverage.",
            severity: :warning,
            rule: "rbs.coverage.environment-build-failed",
            source_family: :builtin
          )
        end

        # Issue #696 — one diagnostic per RUN, not per class: a collision on a widely-inherited class fails
        # every descendant, and thousands of rows about one `.rbs` line is noise, not visibility. The "First
        # failure" clause names the culprit off the error object ({RbsLoader#definition_build_member}), not
        # its message, so it reads the same on a cache hit.
        #
        # Issue #1902 — "first" is first by CLASS NAME, not first recorded: snapshot order is a property of
        # the invocation, so classes are sorted by name and files sorted and deduplicated here.
        def build_rbs_definition_build_failed_diagnostic(failures)
          failures = failures.sort_by { |failure| failure.first.to_s }
          sample_size = 5
          files = failures.flat_map { |failure| Array(failure[3]) }
                          .map { |name| signature_source_label(name.to_s) }.uniq.sort
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "#{failures.size} RBS class definition(s) failed to build: " \
                     "#{sampled(failures.map(&:first), sample_size)}." \
                     "#{first_failure_clause(failures.first)}" \
                     "#{signature_files_clause(failures.first, files, sample_size)} " \
                     "Rigor still treats each class as KNOWN, so calls into it — real methods and typos " \
                     "alike — silently read `Dynamic[top]` instead of resolving, and this run is quieter " \
                     "than it should be rather than cleaner. #{definition_build_advice(failures.first)}",
            severity: selected_core_failure?(failures) ? :error : :warning,
            rule: "rbs.coverage.definition-build-failed",
            source_family: :builtin
          )
        end

        # Issue #2517 — a class that does not build from the selected `core_root:` alone is that explicit choice
        # failing, not a Rigor release disagreeing with the user's `sig/`, so it is an error. A failure that also
        # names a file outside the core (a project `sig/` collision) keeps the warning it has without one.
        def selected_core_failure?(failures)
          core_root = @configuration.core_root
          return false if core_root.nil?

          prefix = File.join(core_root, "")
          failures.any? do |failure|
            buffers = Array(failure[3]).map(&:to_s)
            !buffers.empty? && buffers.all? { |name| name.start_with?(prefix) }
          end
        end

        # The closing advice follows the FIRST failure's error class (#610, #997, #2440, #4147): each class
        # gets its own sentence, and when a `virtual:` (inline RBS) buffer is among the colliding sources the
        # advice never tells the reader to remove it as if it were a file. Every other error class quotes
        # RBS's own message ({Environment::DefinitionBuildError}).
        def definition_build_advice(failure)
          _, error_class, member, buffers, unresolved, _, message = failure
          inline = Array(buffers).any? { |name| name.to_s.start_with?("virtual:") }
          case error_class.to_s.split("::").last
          when "GenericParameterMismatchError"
            "Two signature sources declare the class with a different number of type parameters; make " \
            "the declarations agree (`rbs validate`) to restore type coverage."
          when "InstanceVariableDuplicationError" then variable_duplication_advice("instance variable", failure)
          when "ClassInstanceVariableDuplicationError"
            variable_duplication_advice("class instance variable", failure)
          when "SuperclassMismatchError" then superclass_mismatch_advice(inline)
          when "NoSuperclassFoundError" then no_superclass_advice(member)
          when "InvalidTypeApplicationError" then invalid_type_application_advice(member)
          when *Environment::DefinitionBuildError::DUPLICATE_DECLARATIONS
            "Two signature sources declare the same member; remove the duplicate declaration " \
            "(`rbs validate`) to restore type coverage."
          else
            return unresolved_type_name_advice(unresolved) if unresolved

            Environment::DefinitionBuildError.advice(error_class, message, buffers)
          end
        end

        # The sixth tuple slot ({RbsLoader#variable_mixin_count}) is set only when the failing class mixes in
        # the variable's owner at least twice and the owner declares it once: rbs counts the variable once per
        # mixin. Otherwise — a variable duplicated in the owner itself, inherited or not — the wording follows
        # which sources collide: inline only, inline and a file, two files, or one file declaring it twice.
        def variable_duplication_advice(noun, failure)
          class_name, _, member, buffers, _, mixins = failure
          if mixins.is_a?(Integer) && mixins >= 2
            return mixin_variable_duplication_advice(noun, class_name.to_s.delete_prefix("::"),
                                                     member.to_s.delete_prefix("::"))
          end

          names = Array(buffers).map(&:to_s)
          inline = names.count { |name| name.start_with?("virtual:") }
          if inline >= 2 && inline == names.size
            "Two inline `# @rbs` annotations declare the same #{noun} in one class, and RBS rejects the " \
              "pair even when the types agree; keep one of them to restore type coverage."
          elsif inline.positive?
            "The same #{noun} is declared twice in one class, at least once by an inline `# @rbs` " \
              "annotation, and RBS rejects the pair even when the types agree. Keep one declaration: " \
              "regenerate the committed `.rbs` (`rbs-inline --output`) or remove its copy of the " \
              "variable, or drop the annotation from the `.rb` file, to restore type coverage."
          elsif names.size >= 2
            "Two signature files declare the same #{noun} in one class, and RBS rejects the pair even " \
              "when the types agree; keep one declaration (`rbs validate`) to restore type coverage."
          else
            "The same #{noun} is declared twice in one class, and RBS rejects the pair even when the " \
              "types agree; keep one declaration (`rbs validate`) to restore type coverage."
          end
        end

        def mixin_variable_duplication_advice(noun, klass, owner)
          "`#{klass}` mixes in `#{owner}` (`include`, `extend` or `prepend`) more than once, in one " \
            "declaration or across several, and RBS counts each #{noun} `#{owner}` declares once per mixin. " \
            "Keep a single mixin of `#{owner}` in `#{klass}` (a committed `rbs-inline --output` file and the " \
            "`.rb` file it came from count as two declarations) to restore type coverage."
        end

        def superclass_mismatch_advice(inline)
          advice = "Two declarations of the class name different superclasses; make them name the same " \
                   "one, or leave the superclass off every declaration but one (a reopening needs none), " \
                   "to restore type coverage."
          return advice unless inline

          "#{advice} Where one side is an inline annotation, fix the annotation and regenerate the " \
            "committed `.rbs` (`rbs-inline --output`), or remove the committed copy."
        end

        def no_superclass_advice(member)
          name = member.to_s.delete_prefix("::")
          subject = name.empty? ? "A superclass" : "`#{name}`"
          "#{subject} is named as a superclass, but no loaded signature declares it; declare it in your " \
            "`sig/` (or load the library that does through `libraries:`), or re-run `rigor sig-gen` if " \
            "the signature was generated, to restore type coverage."
        end

        def invalid_type_application_advice(member)
          name = member.to_s.delete_prefix("::")
          subject = name.empty? ? "a type" : "`#{name}`"
          "A signature applies #{subject} with the wrong number of type arguments, or applies them to the " \
            "wrong class; match the arguments to the type parameters the class declares (`rbs validate`) " \
            "to restore type coverage."
        end

        # Issue #997 — `unresolved` is {RbsLoader#unresolved_type_name_detail}'s `[token, location,
        # refinement_hint]`. `refinement_hint` turns the message into a fix: the token is not a typo to
        # chase down but the start of a Rigor refinement name that is not valid in an RBS type position, and
        # the reader is told the spelling that IS valid today. Without a hint, the token is named with its
        # position and the reader is left with the same "not a duplicate" correction plus a typo/missing-load
        # check — still narrower than the duplicate-declaration wording it replaces.
        def unresolved_type_name_advice(unresolved)
          token, location, refinement_hint = unresolved
          position = location ? " at `#{location}`" : ""
          if refinement_hint
            "`#{token}`#{position} does not name a type RBS can resolve; it is the start of the Rigor " \
              "refinement `#{refinement_hint}`, which is not valid in an RBS type position. Write it as " \
              "an `%a{rigor:v1:param: name is #{refinement_hint}}` (or `return:` / `assert`) annotation " \
              "alongside the plain RBS type instead — see docs/manual/16-rbs-extended-annotations.md — " \
              "to restore type coverage."
          else
            "One signature source names `#{token}`#{position}, which is not a type RBS can resolve; fix " \
              "the typo, or if it names a class, confirm it is loaded (`rbs validate`) to restore type " \
              "coverage."
          end
        end

        # `[class_name, error_class, member, buffers, unresolved_type_name_detail, …]`. The member is nil for
        # the error classes that carry no name at all (`RecursiveAncestorError`), and the clause then names
        # the error class alone rather than inventing a member.
        def first_failure_clause(failure)
          _, error_class, member, = failure
          return " First failure: #{error_class}." if member.nil? || member.empty?

          " First failure: #{error_class} on `#{member}`."
        end

        # Identical on a cache HIT: the ADR-54 env cache drops location POSITIONS but keeps each buffer's
        # NAME, so a warm run names the same files a cold one does. Where a name is absent anyway, the
        # reconstructed {RbsLoader::CACHED_LOCATION_BUFFER_NAME} sentinel is filtered out and the clause is
        # omitted, rather than naming `<cached>` as if it were a path.
        def signature_files_clause(failure, files, sample_size)
          return "" if files.empty?

          label = Environment::DefinitionBuildError.files_label(failure[1], failure[4])
          " #{label}: #{sampled(files, sample_size)}."
        end

        # "a, b, c, and N more" — the sampling shape every `rbs.coverage.*` message above uses.
        def sampled(names, sample_size)
          sample = names.first(sample_size)
          suffix = names.size > sample_size ? ", and #{names.size - sample_size} more" : ""
          "#{sample.join(', ')}#{suffix}"
        end

        # Issue #784 — one `:error` row per RUN, not per file: the scan is one memoised build over the whole
        # overlay ({Environment#hkt_registry}), so every file hit the same failure. `:error`, unlike its
        # three `:warning` siblings, because post-#783 the scan raising is an ANALYZER defect no user `sig/`
        # could trigger on its own — and the run was already non-zero via the per-file rescue before this
        # row made the reason legible.
        #
        # `:rbs_build` (via {CrashSignature::RBS_BUILD_FAILURE_RULES}), not `:check_rule`: the analysis ran
        # to completion over a DEGRADED universe, so a consumer gating on
        # {CrashSignature.discards_file_analysis?} must keep reading this run's diagnostics.
        def build_rbs_hkt_scan_failed_diagnostic(failure)
          error_class, first_line, frame, stage = failure
          relative_frame = CrashSignature.relativize_frame(frame)
          frame_clause = relative_frame ? " at #{relative_frame}" : ""
          raised = "(#{error_class}): #{first_line}#{frame_clause}."
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: stage == :overlay ? hkt_overlay_failed_message(raised) : hkt_scan_failed_message(raised),
            severity: :error,
            rule: "rbs.coverage.hkt-scan-failed",
            source_family: :builtin
          )
        end

        def hkt_scan_failed_message(raised)
          "The implicit HKT scan over RBS `type` aliases raised #{raised} Rigor fell back to the bundled " \
            "and plugin HKT registrations, so a recursive `type` alias in your `.rbs` or an installed " \
            "`rbs collection` no longer registers as a type constructor and reads its bound " \
            "(`Dynamic[top]`) instead — this run is quieter than it should be, not cleaner. " \
            "This is an analyzer defect, not a problem with your signatures; please report it " \
            "with the message above."
        end

        # Issue #791 — the overlay stage of the same build: what failed is the aggregation of the loaded
        # plugins' manifest-declared HKT entries, and the degradation is narrower (only the plugin entries
        # are missing), so both the wording and the fallback sentence differ from the scan's.
        def hkt_overlay_failed_message(raised)
          "Building the plugin HKT overlay raised #{raised} Rigor skipped every plugin-declared HKT " \
            "registration and analysed with the bundled ones plus your own `.rbs` overlay, so a type " \
            "constructor a plugin declares reads its bound (`Dynamic[top]`) instead — this run is " \
            "quieter than it should be, not cleaner. This is a defect in the named plugin or in Rigor, " \
            "not a problem with your signatures; report it with the message above, or remove the plugin " \
            "from `plugins:` to analyse without it."
        end

        # The absolute path is what the loader records; the user thinks in project-relative terms.
        # Issue #2440 — a `virtual:<plugin>:<path>` buffer is named by the `.rb` file it was synthesized
        # from, which is the file the user can open; the plugin id says how it became RBS.
        def signature_source_label(name)
          prefix, plugin_id, path = name.split(":", 3)
          return relative_signature_path(name) unless prefix == "virtual" && plugin_id && path && !path.empty?

          "#{relative_signature_path(path)} (inline RBS via #{plugin_id})"
        end

        def relative_signature_path(path)
          root = "#{Dir.pwd}#{File::SEPARATOR}"
          path.start_with?(root) ? path.delete_prefix(root) : path
        end

        def build_rbs_synthesized_namespace_diagnostic(synthesized)
          sample_size = 5
          sample = synthesized.first(sample_size)
          suffix = synthesized.size > sample_size ? ", and #{synthesized.size - sample_size} more" : ""
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "#{synthesized.size} RBS namespace(s) under `signature_paths:` are " \
                     "referenced by qualified declarations (e.g. `class Foo::Bar`) but never " \
                     "declared: #{sample.join(', ')}#{suffix}. `rbs validate` rejects this; " \
                     "Rigor synthesized the missing `module`(s) so the signatures still " \
                     "resolve. Declare each (`module <name>` / `class <name>`) in your RBS to " \
                     "make the sig set valid upstream.",
            severity: :info,
            rule: "rbs.coverage.synthesized-namespace",
            source_family: :builtin
          )
        end

        def build_rbs_plugin_signature_stood_down_diagnostic(entry)
          path, class_name, existing_arity, incoming_arity, existing_file = entry
          displaced_by = displacing_source_phrase(existing_file)
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "`#{relative_signature_path(path.to_s)}` (a signature file a plugin contributes) declares " \
                     "`#{class_name.to_s.delete_prefix('::')}` with #{type_parameter_phrase(incoming_arity)}, " \
                     "but #{displaced_by} already declares it with #{type_parameter_phrase(existing_arity)}. " \
                     "Two declarations of one class at different generic arity fail its definition build, so " \
                     "the plugin's file stood down: calls into the class resolve against the other " \
                     "declaration, and the plugin's element typing for it is unavailable while both are " \
                     "loaded. Expected when a bundled plugin and an `rbs collection install` both declare " \
                     "the class; nothing to fix unless you want the plugin's typing back, which needs the " \
                     "other source to stop declaring the class.",
            severity: :info,
            rule: "rbs.coverage.plugin-signature-stood-down",
            source_family: :builtin
          )
        end

        # Issue #2422 — one plugin signature file that loaded without the declarations another source also makes,
        # naming each (sampled) with the file whose declaration was used instead. One row per file, not per
        # declaration: an `rbs collection install` of a gem can overlap the plugin for it on hundreds. A method
        # that composed with the other source's as an overload is not here; the plugin's overloads still bind.
        # The wording covers a superclass a plugin's class header gave up (#2439) as well as a member.
        def build_rbs_plugin_member_stood_down_diagnostic(path, rows)
          labels = rows.map do |_path, declaration, _, _, cause_file|
            cause = cause_file.nil? || cause_file.empty? ? "" : " (#{relative_signature_path(cause_file.to_s)})"
            "`#{declaration}`#{cause}"
          end
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "`#{relative_signature_path(path.to_s)}` (a signature file a plugin contributes) loaded without " \
                     "#{rows.size} declaration(s) another signature source already makes: #{sampled(labels, 10)}. " \
                     "Conflicting declarations (two of one method or constant, or two different superclasses " \
                     "of one class) fail the build, so the plugin's stood down and the other source's, named in " \
                     "parentheses, is used; the rest of the plugin's file still " \
                     "loads. Nothing to fix unless you want the plugin's typing back, which needs that source to " \
                     "stop declaring it.",
            severity: :info,
            rule: "rbs.coverage.plugin-signature-stood-down",
            source_family: :builtin
          )
        end

        def build_rbs_vendored_signature_stood_down_diagnostic(entry)
          dir, declarations, whole = entry
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: vendored_standdown_message(dir, declarations, whole),
            severity: :info,
            rule: "rbs.coverage.vendored-signature-stood-down",
            source_family: :builtin
          )
        end

        def vendored_standdown_message(dir, declarations, whole)
          subject = "Rigor's vendored `#{dir}` signatures (loaded because the project requires `#{dir}` or lists " \
                    "it under `libraries:`)"
          return vendored_whole_standdown_message(subject, dir, declarations) if whole

          vendored_partial_standdown_message(subject, declarations)
        end

        # One sentence per kind of stand-down present ({Environment::GatedSignaturePlan.standdowns}' reasons).
        VENDORED_STANDDOWN_SENTENCES = {
          "member" => "left out %<count>d method declaration(s) another signature source also makes, since two " \
                      "declarations of one method fail the class's definition build, and uses the other " \
                      "source's: %<list>s.",
          "type" => "stood %<count>d type(s) down whole, keeping only the types nested in them, because another " \
                    "source declares each with a different kind (class or module) or generic arity, or the type " \
                    "failed to build beside that source's declaration: %<list>s.",
          "open" => "kept %<count>d type(s) without their superclass, because each failed to build beside the " \
                    "other signatures although no other source declares it; calls they no longer answer read " \
                    "untyped rather than undefined: %<list>s."
        }.freeze
        private_constant :VENDORED_STANDDOWN_SENTENCES

        def vendored_partial_standdown_message(subject, declarations)
          sentences = VENDORED_STANDDOWN_SENTENCES.filter_map do |reason, template|
            group = declarations.select { |entry| (entry[2] || "member") == reason }
            next if group.empty?

            format(template, count: group.size, list: sampled(vendored_standdown_labels(group), 5))
          end
          "#{subject} loaded without some of their declarations. Rigor #{sentences.join(' Rigor ')} The rest of the " \
            "vendored signatures still load. Nothing to fix unless the other declaration is an outdated copy; " \
            "removing it brings the vendored one back."
        end

        def vendored_whole_standdown_message(subject, dir, declarations)
          labels = vendored_standdown_labels(declarations)
          clashes = labels.empty? ? "" : " Declarations it clashed with: #{sampled(labels, 5)}."
          "#{subject} stood down " \
            "entirely: a type they declare failed to build beside the other signature sources even with the " \
            "clashing declarations left out, so calls into `#{dir}`'s API resolve only against what those " \
            "sources declare.#{clashes}"
        end

        def vendored_standdown_labels(declarations)
          declarations.map do |declaration, cause_file|
            cause = cause_file.nil? ? "" : " (#{relative_signature_path(cause_file.to_s)})"
            "`#{declaration}`#{cause}"
          end
        end

        def displacing_source_phrase(existing_file)
          return "another loaded signature source" if existing_file.nil?

          "`#{relative_signature_path(existing_file.to_s)}`"
        end

        def type_parameter_phrase(arity)
          case arity
          when nil, 0 then "no type parameters"
          when 1 then "1 type parameter"
          else "#{arity} type parameters"
          end
        end

        def build_rbs_coverage_missing_diagnostic(missing)
          sample_size = 5
          sample = missing.first(sample_size).map(&:gem_name)
          suffix = missing.size > sample_size ? ", and #{missing.size - sample_size} more" : ""
          Diagnostic.new(
            path: @configuration.config_display_path,
            line: 1,
            column: 1,
            message: "#{missing.size} gem(s) in Gemfile.lock have no RBS available: " \
                     "#{sample.join(', ')}#{suffix}. " \
                     "Consider `rbs collection install` to fetch community RBS from " \
                     "`ruby/gem_rbs_collection`, ship `sig/` in the gem itself, or " \
                     "opt the gem into `dependencies.source_inference:` in `.rigor.yml`.",
            severity: :info,
            rule: "rbs.coverage.missing-gem",
            source_family: :builtin
          )
        end

        # ADR-13 slice 3b — drains the per-run {RbsExtended::Reporter} into one `:info` diagnostic per
        # accumulated event (`rbs-extended.unresolved`, `shape.lossy-projection`,
        # `rbs-extended.hkt-directive-invalid` (#785), `rbs-extended.deprecated-form` (ADR-109 WD3)); the
        # severity profile re-stamps them per project taste. Every stream carries its `(path, line, column)`
        # flattened off the annotation's `RBS::Location` for the pool drain channel.
        def rbs_extended_reporter_diagnostics
          unresolved_payload_diagnostics + lossy_projection_diagnostics + hkt_directive_diagnostics +
            deprecated_form_diagnostics
        end

        def unresolved_payload_diagnostics
          @rbs_extended_reporter.unresolved_payloads.map do |entry|
            build_positioned_reporter_diagnostic(
              entry,
              rule: "dynamic.rbs-extended.unresolved",
              message: "`RBS::Extended` directive payload could not be resolved: " \
                       "#{entry.payload.inspect}. Check for typos or enable a plugin " \
                       "that contributes the referenced type vocabulary."
            )
          end
        end

        def lossy_projection_diagnostics
          @rbs_extended_reporter.lossy_projections.map do |entry|
            build_positioned_reporter_diagnostic(
              entry,
              rule: "dynamic.shape.lossy-projection",
              message: "Shape projection `#{entry.head}` applied to a carrier without a " \
                       "literal shape; the projection degrades to the input type. Author " \
                       "a `HashShape` / `Tuple` carrier or accept the unchanged result."
            )
          end
        end

        # ADR-109 WD3 — one row per annotation still written in a spelling the grammar accepts but no
        # longer displays. The row names the replacement because the deprecation window exists for exactly
        # this edit, and it stays `:info`: the annotation resolved, the run is as green as it was.
        def deprecated_form_diagnostics
          @rbs_extended_reporter.deprecated_forms.map do |entry|
            build_positioned_reporter_diagnostic(
              entry,
              rule: "dynamic.rbs-extended.deprecated-form",
              message: "`#{entry.payload}` is a deprecated spelling; write `#{entry.replacement}`. The " \
                       "angle-bracket integer range is accepted for one deprecation window and removed " \
                       "at the next compatibility break (ADR-109)."
            )
          end
        end

        # Issue #785 — one row per declined HKT directive. The consequence sentence is the point: the parser
        # is fail-soft, so nothing else in the run tells the author that the constructor they registered is
        # not there and that every `App[…]` naming it silently reads its bound.
        def hkt_directive_diagnostics
          @rbs_extended_reporter.hkt_directive_errors.map do |entry|
            build_positioned_reporter_diagnostic(
              entry,
              rule: "dynamic.rbs-extended.hkt-directive-invalid",
              message: "`RBS::Extended` HKT directive was declined: #{entry.message}. The type " \
                       "constructor stays unregistered, so an `App[...]` carrier naming it reads " \
                       "its bound (`Dynamic[top]`) instead of the type function."
            )
          end
        end

        # ADR-32 WD6 — drains the per-run {Plugin::SourceRbsSynthesisReporter} into
        # `source-rbs-synthesis-failed` `:info` diagnostics. Each entry names the plugin that owns the
        # synthesizer, the source file the rbs-inline parser couldn't process, and the upstream error
        # message. The synthesizer-emitting plugin (currently only `rigor-rbs-inline`) treats a parse
        # failure as a no-contribution event so analysis continues; this stream surfaces the failure so the
        # user can see which files contributed nothing and why.
        #
        # Severity profile re-stamps the rule per project taste.
        def source_rbs_synthesis_diagnostics
          return [] if @source_rbs_synthesis_reporter.empty?

          entries = @source_rbs_synthesis_reporter.entries
          rows = entries.map do |entry|
            case entry.kind
            when :not_honoured then not_honoured_diagnostic(entry)
            when :contradiction then contradicting_signature_diagnostic(entry)
            else synthesis_failed_diagnostic(entry)
            end
          end
          rows + synthesis_summary_diagnostics(entries)
        end

        # ADR-141 WD5 — a synthesizer that answers `#run_summary` totals its own notices in one run-level `:info`
        # row at the configuration file (the `rigor-rbs-inline` plugin: the grammar only the `rbs-inline` gem
        # reads that the built-in reader dropped). It reads the notices back from the reporter, so the row is
        # the same whether a file's synthesis ran or was served from the cache.
        def synthesis_summary_diagnostics(entries)
          registry = plugin_registry
          return [] if registry.nil?

          registry.source_rbs_synthesizers.filter_map do |plugin, callable|
            next unless callable.respond_to?(:run_summary)

            id = plugin.manifest.id
            notices = entries.filter_map do |entry|
              [entry.path, entry.message] if entry.plugin_id == id && entry.kind == :not_honoured
            end
            summary = callable.run_summary(notices)
            next if summary.nil?

            Diagnostic.new(
              path: @configuration.config_display_path, line: 1, column: 1,
              message: "plugin `#{id}`: #{summary}",
              severity: :info,
              rule: "source-rbs-annotation-not-honoured",
              source_family: :builtin
            )
          end
        end

        # ADR-112 WD5 / issue #1075 — a member whose two declarations contradict, or whose refinement is
        # outside its own declared type. An error in every profile: the false-positive discipline is carried
        # by the rule's narrow definition of a contradiction, never by the severity (ADR-112 WD5). The message
        # is composed where the record is read ({Environment.record_member_consistency}), since only there
        # are both sources' paths at hand.
        def contradicting_signature_diagnostic(entry)
          Diagnostic.new(
            path: entry.path, line: entry.line || 1, column: 1,
            message: entry.message,
            severity: :error,
            rule: CheckRules::RULE_CONTRADICTING_SIGNATURE,
            source_family: :builtin
          )
        end

        def synthesis_failed_diagnostic(entry)
          Diagnostic.new(
            path: entry.path, line: 1, column: 1,
            message: "plugin `#{entry.plugin_id}` failed to synthesise RBS from this file: " \
                     "#{entry.message}. The file's analysis falls back to no inline-RBS " \
                     "contribution. Fix the inline-RBS comment grammar or remove the " \
                     "annotation to silence this diagnostic.",
            severity: :info,
            rule: "source-rbs-synthesis-failed",
            source_family: :builtin
          )
        end

        # ADR-32 WD12 — the synthesis SUCCEEDED; one annotation inside it was parsed and then contributed
        # nothing. Distinct from the failure above in the only way that matters to the reader: the rest of
        # the file's annotations ARE in effect, so the advice is to fix one comment, not to distrust the file.
        def not_honoured_diagnostic(entry)
          Diagnostic.new(
            path: entry.path, line: 1, column: 1,
            message: "plugin `#{entry.plugin_id}` parsed an inline-RBS annotation in this file but did " \
                     "not honour it: #{entry.message} Unless that says otherwise, the file's other annotations " \
                     "are unaffected.",
            severity: :info,
            rule: "source-rbs-annotation-not-honoured",
            source_family: :builtin
          )
        end

        # ADR-10 slice 5c — drains the per-run {DependencySourceInference::BoundaryCrossReporter} into
        # advisory `:info` diagnostics: both RBS and a `mode: :full` gem's catalog have an opinion on the
        # same method, and RBS wins on dispatch. Anchored at `.rigor.yml` — the crossing is
        # per-method-per-gem, not per-call-site.
        def boundary_cross_diagnostics
          return [] if @boundary_cross_reporter.empty?

          @boundary_cross_reporter.entries.map do |entry|
            Diagnostic.new(
              path: @configuration.config_display_path, line: 1, column: 1,
              message: "`#{entry.class_name}##{entry.method_name}` is contributed by both " \
                       "RBS (#{entry.rbs_display}) and the `mode: :full` opt-in gem " \
                       "`#{entry.gem_name}`. RBS wins on dispatch; verify the gem source " \
                       "has not drifted from its RBS contract.",
              severity: :info,
              rule: "dynamic.dependency-source.boundary-cross",
              source_family: :builtin
            )
          end
        end

        # Issue #959 — one `:info` row per plugin whose {Plugin::IoBoundary} refused reads, naming the count
        # and the first path. `TrustPolicy#allow_read?` stays `File.absolute_path`-only per ADR-2, so a
        # project rooted under a symlink can have every plugin read refused with nothing said about it.
        #
        # Cached like the other run-level rows: the refusal history is deterministic for the configuration,
        # so a later warm HIT correctly re-serves the MISS's row, and it never routes through
        # `IncrementalSession`'s per-file cache (#788).
        #
        # Two sources (issue #1900), summed per plugin: the coordinator-side registry's own boundaries and
        # `pooled_trust_refusals` ({Runner::PoolCoordinator#merge_trust_refusals}). The count is per refused
        # ATTEMPT; workers report only what they added so nothing is double-counted. Rows follow registry
        # (plugin load) order, which every mode shares.
        def plugin_trust_refusal_diagnostics
          return [] if plugin_registry.empty?

          pooled = Array(pooled_trust_refusals).to_h { |record| [record[:plugin_id], record] }
          plugin_registry.plugins.filter_map do |plugin|
            summary = combined_refusal_summary(pooled[disclosure_plugin_id(plugin)], plugin)
            plugin_trust_refusal_diagnostic(plugin, summary) if summary
          end
        end

        # Issue #1051 — the run-scoped plugin disclosures ({Plugin::Base#disclose_once}): three sources
        # (coordinator registry, de-duplicated `pooled_run_disclosures`, replayed `served_run_disclosures`
        # per #2020) feed one table keyed `[plugin id, key]`, first registration wins, so a run emits one
        # row per pair no matter how many workers reached it.
        #
        # Emitted order is `(registry position, key)`, NOT registration order — registration order is a
        # function of `--workers N`, while registry position (plugin load order) is what both modes share.
        # Every row sits at `.rigor.yml:1:1` (see {Plugin::Base#disclose_once}); positioned batches
        # ({Plugin::Base#emit_once}) share the table but not this stream.
        def plugin_run_disclosure_diagnostics
          ordered_run_disclosure_records
            .reject { |record| record.key?(:diagnostics) }
            .map { |record| run_disclosure_diagnostic(record) }
        end

        # Issue #1060 — the positioned batches ({Plugin::Base#emit_once}) from the same table: first
        # registration of a key wins whole, every row keeps the plugin's position, and the engine only
        # stamps `source_family: "plugin.<id>"`. Appended after the per-file stream, not in the run-level
        # block — these rows are about files, usually not analysed targets, so there is no file slot.
        def plugin_run_emission_diagnostics
          ordered_run_disclosure_records
            .select { |record| record.key?(:diagnostics) }
            .flat_map { |record| record[:diagnostics].map { |row| run_emission_diagnostic(row, record[:plugin_id]) } }
        end

        def ordered_run_disclosure_records
          registry = plugin_registry
          return [] if registry.empty?

          positions = {}
          registry.plugins.each_with_index { |plugin, index| positions[disclosure_plugin_id(plugin)] ||= index }
          collect_run_disclosure_records(registry)
            .sort_by { |record| [positions.fetch(record[:plugin_id], positions.size), record[:key].to_s] }
        end

        def collect_run_disclosure_records(registry)
          records = {}
          Array(pooled_run_disclosures).each do |record|
            records[[record[:plugin_id], record[:key]]] ||= record
          end
          registry.plugins.each do |plugin|
            plugin_id = disclosure_plugin_id(plugin)
            Array(plugin.run_disclosure_records).each do |record|
              records[[plugin_id, record[:key]]] ||= record.merge(plugin_id: plugin_id)
            end
          rescue StandardError
            next
          end
          # Issue #2020 — last, so a row this run registered afresh wins over the replay of the same key.
          Array(@served_run_disclosures_reader.call).each do |record|
            records[[record[:plugin_id], record[:key]]] ||= record
          end
          records.values
        end

        def run_disclosure_diagnostic(record)
          Diagnostic.new(
            path: @configuration.config_display_path, line: 1, column: 1,
            message: record.fetch(:message),
            severity: record.fetch(:severity),
            rule: record.fetch(:rule),
            source_family: "plugin.#{record[:plugin_id]}"
          )
        end

        def run_emission_diagnostic(row, plugin_id)
          Diagnostic.new(
            path: row.path, line: row.line, column: row.column,
            message: row.message,
            severity: row.severity,
            rule: row.rule,
            source_family: "plugin.#{plugin_id}"
          )
        end

        def disclosure_plugin_id(plugin)
          plugin.manifest.id
        rescue StandardError
          plugin.class.to_s
        end

        # The coordinator's own record first when it has one: on a pooled run it holds the `#init` reads
        # (every registry runs `#init`; the workers' drains start after it), which `--workers 0` makes before
        # `#prepare` and before any file, so its first path is the one a sequential run names. Not so after a
        # Ractor-backend degrade, where this record also holds the re-analysed files' refusals and is named
        # ahead of a worker's `#prepare` path; the count is right either way.
        def combined_refusal_summary(pooled, plugin)
          local = begin
            plugin.io_boundary.refusal_summary
          rescue StandardError
            nil
          end
          return local || pooled if pooled.nil? || local.nil?

          local.merge(count: local[:count] + pooled[:count])
        end

        def plugin_trust_refusal_diagnostic(plugin, summary)
          plugin_id = plugin.manifest.id
          Diagnostic.new(
            path: @configuration.config_display_path, line: 1, column: 1,
            message: "plugin #{plugin_id.inspect} had #{summary[:count]} read(s) refused by the trust " \
                     "policy; first refused path: #{summary[:first_path].inspect}, outside read root " \
                     "#{summary[:nearest_root].inspect}. Spell the path the way that read root spells it " \
                     "(a symlink alias such as macOS' /tmp does not match its real path), or add a " \
                     "`plugins_io.allowed_paths:` entry in .rigor.yml covering the path.",
            severity: :info,
            rule: "plugin_trust.read-refused",
            source_family: :builtin
          )
        rescue StandardError
          nil
        end

        def build_reporter_diagnostic(source_location, rule:, message:)
          path, line, column = location_fields(source_location)
          Diagnostic.new(
            path: path, line: line, column: column,
            message: message, severity: :info, rule: rule, source_family: :builtin
          )
        end

        # The {RbsExtended::Reporter} form of the builder above: its four streams carry the position as
        # `(path, line, column)` primitives rather than as the `RBS::Location` a conformance record holds,
        # because they cross the pool drain channel (#785, #805). A missing component falls back exactly as
        # {#location_fields} does for a missing location.
        def build_positioned_reporter_diagnostic(entry, rule:, message:)
          path = entry.path.to_s
          Diagnostic.new(
            path: path.empty? ? ".rigor.yml" : path,
            line: entry.line || 1,
            column: entry.column || 1,
            message: message, severity: :info, rule: rule, source_family: :builtin
          )
        end

        def location_fields(source_location)
          return [".rigor.yml", 1, 1] if source_location.nil?

          path = location_path(source_location)
          line = source_location.respond_to?(:start_line) ? source_location.start_line : 1
          column = source_location.respond_to?(:start_column) ? source_location.start_column + 1 : 1
          [path, line, column]
        rescue StandardError
          [".rigor.yml", 1, 1]
        end

        def location_path(source_location)
          buffer = source_location.respond_to?(:buffer) ? source_location.buffer : nil
          return ".rigor.yml" if buffer.nil? || !buffer.respond_to?(:name)

          name = buffer.name.to_s
          name.empty? ? ".rigor.yml" : name
        end

        # ADR-8 § "Severity profile" — re-stamps each diagnostic's severity from the configured profile +
        # per-rule overrides, dropping any that resolve to `:off`. Delegates to the shared {SeverityStamp} so
        # the ADR-87 WD4 boot-slimming hit path applies the identical final filter.
        def apply_severity_profile(diagnostics)
          SeverityStamp.apply(diagnostics, @configuration)
        end

        private

        def plugin_registry
          @plugin_registry_reader.call
        end

        def dependency_source_index
          @dependency_source_index_reader.call
        end

        def pool_mode?
          @pool_mode_reader.call
        end

        def cached_plugin_prepare_diagnostics
          @cached_plugin_prepare_diagnostics_reader.call
        end

        def pooled_run_disclosures
          @pooled_run_disclosures_reader.call
        end

        def pooled_trust_refusals
          @pooled_trust_refusals_reader.call
        end

        def pre_eval_diagnostics_from_scanner
          @pre_eval_diagnostics_from_scanner_reader.call
        end
      end
    end
  end
end
