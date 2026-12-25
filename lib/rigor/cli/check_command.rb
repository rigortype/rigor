# frozen_string_literal: true

require "fileutils"
require "optionparser"
require "tempfile"

require_relative "../json_text"
require_relative "../configuration"
require_relative "../config_audit"
require_relative "../analysis/result"
require_relative "../analysis/rule_catalog"
# The baseline filter runs on EVERY exit path — including the ADR-87 WD4 cache-HIT fast path, which skips
# `load_check_dependencies` — so it must be a load-time require. It pulls only YAML, never the engine.
require_relative "../analysis/baseline"
require_relative "../analysis/edit_replay"
require_relative "command"
require_relative "options"
require_relative "diagnostic_formats"
require_relative "../ci_detector"
require_relative "json_document"
# ADR-87 WD4 — `coverage_scan` and `check_runner_factory` both pull the inference engine, so they are required
# lazily (in `invoke_check` / `compute_coverage`) rather than at load time: an ordinary check whose
# result the run-cache probe serves must reach the hit verdict without `rigor/inference` in $LOADED_FEATURES.

module Rigor
  class CLI
    # Executes `rigor check` — the analyzer's primary command.
    #
    # The other subcommands delegate to a `CLI::Command` subclass once they grow beyond a few lines; `check` is the
    # largest of them, owning option parsing, the baseline filter (ADR-22), the incremental modes (ADR-46), cache-stats
    # reporting, editor mode, the CI-native output formats (ADR-51), and the diagnostic-only / heap / budget appendices.
    # Keeping it in its own class follows the same dispatch-vs-implementation split the rest of the CLI uses and keeps
    # `Rigor::CLI` focused on dispatch.
    #
    # The class-length budget is relaxed (as on `Rigor::CLI` itself) because `check` aggregates several independent
    # concerns that are clearer read together than split across micro-classes.
    class CheckCommand < Command # rubocop:disable Metrics/ClassLength
      # Issue #812 — `--fail-on=SEVERITY` raises the exit-status bar above the default (`:error`-only).
      # Orders the three severities a diagnostic can carry once it survives {SeverityStamp} (`:off` rows are
      # dropped upstream and never reach a `Result`, so they are not a member here).
      FAIL_ON_RANK = { info: 0, warning: 1, error: 2 }.freeze

      # @return CLI exit status.
      #
      # Deferred YJIT enablement (Runtime::Jit) is armed by `CLI#dispatch` for every command, this
      # one included, before any analysis work runs.
      def run # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
        # ADR-87 WD4 — parse options + resolve config WITHOUT the inference engine, so the run-cache hit probe
        # can run first. The heavy engine (`load_check_dependencies`) loads only on a miss / non-cacheable run.
        options = parse_check_options
        return CLI::EXIT_USAGE unless valid_fail_on_option?(options)

        buffer = Options.resolve_buffer_binding(options, err: @err)
        return CLI::EXIT_USAGE if buffer == :usage_error

        configuration = load_check_configuration(options)
        configuration = apply_bleeding_edge_override(configuration, options)
        config_warnings = warn_unresolved_config(configuration)
        cache_root = configuration.cache_path
        handle_clear_cache(cache_root, options.fetch(:format)) if options.fetch(:clear_cache)

        # ADR-87 WD4 — try to serve the whole run from the ADR-45 cache before booting the engine. A hit boots
        # only CLI + config + cache + digest code (no `rigor/inference`), skipping the plugin prepass + env
        # build entirely.
        served = serve_from_run_cache(configuration, options, buffer, cache_root, config_warnings)
        return served unless served.nil?

        load_check_dependencies
        special = dispatch_special_check_mode(configuration, options, cache_root, buffer)
        return special unless special.nil?

        invocation = invoke_check(
          configuration: configuration, options: options,
          buffer: buffer, cache_root: cache_root
        )
        runner = invocation.runner
        raw_result = invocation.result
        settle_run_stats(raw_result.stats)
        result = apply_baseline_filter(raw_result, configuration, options)

        coverage = compute_coverage(runner, configuration, options)
        write_result(result, options.fetch(:format), coverage: coverage, config_warnings: config_warnings,
                                                     fail_on: options.fetch(:fail_on))
        emit_ci_detected_output(result, options)
        write_run_stats(result.stats) if result.stats
        write_trace_appendices
        runner.cache_store&.evict!
        write_cache_stats(cache_root, runner.cache_store, options.fetch(:format)) if options.fetch(:cache_stats)

        exit_code = result.success? ? 0 : 1
        exit_code = 1 if baseline_strict_violation?(raw_result.diagnostics, configuration, options)
        exit_code = 1 if fail_on_violation?(result.diagnostics, options)
        exit_code
      end

      # The parser this command parses with, built without parsing anything: the catalogue reads the
      # flags and formats from it (ADR-126 WD3). `options` is only written by the switches' blocks.
      def option_parser(options = {}) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
        OptionParser.new do |opts| # rubocop:disable Metrics/BlockLength
          opts.banner = "Usage: rigor check [options] [paths]"
          Options.add_config(opts, options)
          Options.add_format(opts, options,
                             "Output format: text, json, sarif, github, gitlab, checkstyle, junit, teamcity",
                             formats: %w[text json] + DiagnosticFormats::FORMATS)
          opts.on("--explain", "Surface fail-soft fallback events as :info diagnostics") { options[:explain] = true }
          opts.on("--cache-stats", "Print on-disk cache inventory at end of run") { options[:cache_stats] = true }
          opts.on("--coverage",
                  "Add a type-precision coverage block (an extra precision pass over the analyzed files)") do
            options[:coverage] = true
          end
          opts.on("--clear-cache", "Remove the .rigor/cache directory before running") { options[:clear_cache] = true }
          opts.on("--no-cache",
                  "Disable the persistent cache for this run (with --incremental: no snapshot is read or written)") do
            options[:no_cache] = true
          end
          opts.on("--[no-]stats",
                  "Print run summary (files, classes, memory, wall time) to stderr (default: on)") do |value|
            options[:stats] = value
          end
          opts.on("--workers=N", Integer,
                  "Dispatch per-file analysis across N Ractor workers (default: 0; sequential)") do |value|
            options[:workers] = value
          end
          Options.add_editor_mode(opts, options)
          opts.on("--baseline=PATH",
                  "load baseline from PATH (overrides .rigor.yml `baseline:`)") do |value|
            options[:baseline] = value
          end
          opts.on("--no-baseline",
                  "ignore any configured baseline for this run") do
            options[:baseline] = false
          end
          opts.on("--baseline-strict",
                  "fail the run on any baseline drift (CI gate)") do
            options[:baseline_strict] = true
          end
          opts.on("--fail-on=SEVERITY",
                  "exit non-zero on a diagnostic at or above SEVERITY: error (default), warning, or info") do |value|
            # Validated post-parse (`valid_fail_on_option?`, called from `run`) rather than here — see its
            # comment for why an unrecognised value is not raised from inside this block.
            options[:fail_on] = value.to_s.downcase.to_sym
          end
          opts.on("--treat-all-as-inline-rbs",
                  "force-load rigor-rbs-inline with require_magic_comment: false") do
            options[:treat_all_as_inline_rbs] = true
          end
          opts.on("--verify-incremental",
                  "assert incremental analysis matches a full run, then exit") do
            options[:verify_incremental] = true
          end
          opts.on("--verify-incremental-edits=N", Integer,
                  "with --verify-incremental, also replay edits (empty, class/module skeleton, up to 2 " \
                  "one-statement drops) on N files") do |value|
            if value.negative?
              raise OptionParser::InvalidArgument, "--verify-incremental-edits=#{value} (must be 0 or more)"
            end

            options[:verify_incremental] = true
            options[:verify_incremental_edits] = value
          end
          opts.on("--incremental",
                  "re-analyze only files changed since the last run (cross-process cache)") do
            options[:incremental] = true
          end
          opts.on("--no-ci-detect",
                  "do not auto-emit CI-native output when a CI environment is detected") do
            options[:ci_detect] = false
          end
          # ADR-50 § WD2 — `=[LIST]` (not ` [LIST]`) so a bare `--bleeding-edge` never swallows a following positional
          # path: `rigor check --bleeding-edge lib` adopts the whole overlay and checks `lib`.
          opts.on("--bleeding-edge=[LIST]",
                  "adopt the bleeding-edge overlay for this run " \
                  "(all features, or a comma-separated feature-id list)") do |value|
            options[:bleeding_edge] = value.nil? || value.split(",").map(&:strip).reject(&:empty?)
          end
          opts.on("--no-bleeding-edge",
                  "ignore any configured bleeding_edge: selection for this run") do
            options[:bleeding_edge] = false
          end
          opts.on("--no-tolerated-effects",
                  "check effect envelopes as if effects.tolerated: were empty") do
            options[:no_tolerated_effects] = true
          end
        end
      end

      private

      # True when `diagnostics` (already baseline-filtered and severity-resolved — the same list
      # `Result#success?` reads) carries a row at or above the `--fail-on` threshold. With the default
      # `:error` threshold this is exactly `!diagnostics.any?(&:error?)`, i.e. a no-op over the existing exit
      # code — `--fail-on` only ever makes a run *stricter*, never masks an `:error` the old exit code caught.
      def fail_on_violation?(diagnostics, options)
        threshold = FAIL_ON_RANK.fetch(options.fetch(:fail_on))
        diagnostics.any? { |diagnostic| FAIL_ON_RANK.fetch(diagnostic.severity, FAIL_ON_RANK[:error]) >= threshold }
      end

      # True when `options[:fail_on]` (an arbitrary user-typed Symbol at this point — parsing only lower-cases
      # and interns it, see `parse_check_options`) is one of {FAIL_ON_RANK}'s keys; writes a usage note to
      # `@err` and returns false otherwise. Validated as a plain post-parse check rather than raised from
      # inside the `opts.on` block: OptionParser rescues a `ParseError` raised from a switch's own block and
      # rebuilds it as a generic `"invalid argument: --fail-on=<value>"`, discarding any custom message — this
      # way the usage note actually names the accepted values.
      def valid_fail_on_option?(options)
        return true if FAIL_ON_RANK.key?(options.fetch(:fail_on))

        @err.puts("rigor: invalid --fail-on value: #{options.fetch(:fail_on)} (expected error, warning, or info)")
        false
      end

      # The exit code of a run served whole from a run-result slot, engine-free, or nil to run the engine: the
      # plain slot for an ordinary check (ADR-87 WD4), the incremental session's for `--incremental` (ADR-45 WD2).
      def serve_from_run_cache(configuration, options, buffer, cache_root, config_warnings)
        probed = try_run_cache_hit(configuration, options, buffer, cache_root)
        return finalize_cache_hit(probed, configuration, options, config_warnings) unless probed.nil?

        hit = try_incremental_run_hit(configuration, options, buffer, cache_root)
        hit && finalize_incremental_hit(hit, configuration, options)
      end

      # ADR-87 WD4 — attempt the boot-slimming run-cache hit. Returns the cached {Analysis::Result} (severity
      # profile applied, no stats — matching a cache-served `Runner#run`) on a hit, or nil to fall through to
      # the full engine path. Only an ordinary sequential check whose result IS cache-served the same way is
      # eligible; every other mode (below) declines so the full path handles it unchanged.
      def try_run_cache_hit(configuration, options, buffer, cache_root)
        return nil unless run_cache_hit_eligible?(configuration, options, buffer)

        require_relative "../analysis/run_cache_probe"
        Analysis::RunCacheProbe.new(
          configuration: configuration, cache_root: cache_root, explain: options.fetch(:explain)
        ).serve(@argv.empty? ? configuration.paths : @argv)
      end

      # The probe is eligible only for a run the ADR-45 result cache actually serves: a writable cache (not
      # `--no-cache`), no editor buffer, sequential (pool runs are not result-cacheable), and no mode needing
      # the engine (`--coverage` / `--incremental` / `--verify-incremental`) or the runner's own reporting
      # (`--cache-stats`, the `RIGOR_*_TRACE` dev probes). A wrongly-permitted run still MISSES (the entry was
      # never written its way) and falls through — the gate is an optimisation, never a soundness boundary.
      def run_cache_hit_eligible?(configuration, options, buffer)
        buffer.nil? &&
          !options.fetch(:no_cache) && !options.fetch(:coverage) && !options.fetch(:cache_stats) &&
          !options.fetch(:incremental) && !options.fetch(:verify_incremental) &&
          !pool_workers_configured?(options, configuration) &&
          ENV["RIGOR_BUDGET_TRACE"].to_s.empty? && ENV["RIGOR_HEAP_TRACE"].to_s.empty?
      end

      # Any signal that per-file analysis would run in a worker pool (CLI `--workers`, the env override, or the
      # config default). Deliberately over-declines (a false positive only forgoes the fast lane); mirrors
      # {CheckRunnerFactory.resolve_workers} without requiring it (that pulls in the engine). `unreadable` is the
      # answer for a count that does not parse, which the full path's resolver raises on.
      def pool_workers_configured?(options, configuration, unreadable: false)
        cli = options[:workers]
        return Integer(cli).positive? if cli

        env = ENV.fetch("RIGOR_RACTOR_WORKERS", nil)
        return Integer(env).positive? if env && !env.empty?

        configuration.parallel_workers.positive?
      rescue ArgumentError
        unreadable
      end

      # ADR-45 WD2 (#1507) — `rigor check --incremental`'s engine-free null run: serve the run-result slot the
      # incremental session wrote after its last run, when every row of it still validates. Returns an
      # {Analysis::IncrementalRunSlot::Hit}, or nil to run the full incremental path.
      def try_incremental_run_hit(configuration, options, buffer, cache_root)
        return nil unless incremental_run_hit_eligible?(configuration, options, buffer)

        require_relative "../analysis/incremental_run_slot"
        Analysis::IncrementalRunSlot.serve(
          configuration: configuration, cache_root: cache_root, paths: @argv.empty? ? configuration.paths : @argv
        )
      end

      # A plain `--incremental` run the session would answer as a warm recheck and write a slot for. Every other
      # shape declines, and the full path handles it exactly as before: an editor buffer (never saved), `--no-cache`
      # (no store to hold a slot), `--verify-incremental`, a worker pool (the session writes no slot for one: a
      # worker's plugin reads never reach the process that records them), and `--explain` (#1533: the session
      # writes no slot for it — the slot key has no explain slot — so the probe declines rather than answer for a
      # flag its writer never saw). The rest mirror the plain probe: `--coverage`, `--cache-stats` and the
      # `RIGOR_*_TRACE` probes each want the full path's own output.
      def incremental_run_hit_eligible?(configuration, options, buffer)
        options.fetch(:incremental) && buffer.nil? &&
          !options.fetch(:no_cache) && !options.fetch(:explain) && !options.fetch(:coverage) &&
          !options.fetch(:cache_stats) && !options.fetch(:verify_incremental) &&
          !pool_workers_configured?(options, configuration, unreadable: true) &&
          ENV["RIGOR_BUDGET_TRACE"].to_s.empty? && ENV["RIGOR_HEAP_TRACE"].to_s.empty?
      end

      # The tail {#run_incremental_check} gives a warm run, from the slot's answer: the same banner, baseline
      # filter, output and exit code. No fact-surface note, since a warm run never has one.
      def finalize_incremental_hit(hit, configuration, options)
        # The slot is written only for a run whose every row still validates, so nothing was re-analyzed.
        report_incremental_run(true, hit.file_count)
        write_incremental_result(hit.result.diagnostics, configuration, options)
      end

      # ADR-87 WD4 — the engine-free tail for a cache-served hit: baseline filter + output + exit code,
      # mirroring the full path's tail but without stats (a hit collected none), trace appendices (they read
      # engine counters), or eviction (deferred to the next miss). `raw_result` is pre-baseline so the strict
      # gate reads the same diagnostics the full path would.
      def finalize_cache_hit(raw_result, configuration, options, config_warnings)
        result = apply_baseline_filter(raw_result, configuration, options)
        write_result(result, options.fetch(:format), config_warnings: config_warnings,
                                                     fail_on: options.fetch(:fail_on))
        emit_ci_detected_output(result, options)

        exit_code = result.success? ? 0 : 1
        exit_code = 1 if baseline_strict_violation?(raw_result.diagnostics, configuration, options)
        exit_code = 1 if fail_on_violation?(result.diagnostics, options)
        exit_code
      end

      # ADR-46 — the two incremental-analysis check modes handle the run and return its exit code, so `run`
      # short-circuits. Returns nil for an ordinary check, and for editor mode option B when it declines (no reusable
      # snapshot), so the run falls back to single-file scope.
      def dispatch_special_check_mode(configuration, options, cache_root, buffer)
        if options.fetch(:verify_incremental)
          # The gate compares an incremental recheck against a full-run oracle, and a buffer makes the two
          # disagree by construction (the oracle reads the file on disk). Refusing beats the silent wrong
          # answer both incremental modes gave a buffer before #146.
          if buffer
            @err.puts("rigor: --verify-incremental cannot run against an editor buffer " \
                      "(--tmp-file / --instead-of); it compares against a full analysis of the files on disk.")
            return CLI::EXIT_USAGE
          end

          return run_verify_incremental(configuration, options, cache_root)
        end
        return run_incremental_check(configuration, options, cache_root, buffer) if options.fetch(:incremental)

        nil
      end

      # ADR-85 WD1 — the persistent cache the incremental session threads into each internal Runner so plugin
      # `#prepare` producers (the ADR-9/#74/ADR-60 WD3 record-and-validate caches) and the RBS environment serve
      # from disk across processes / rechecks rather than recomputing every invocation. Honors `--no-cache` (nil
      # = no store), mirroring {CheckRunnerFactory}. The whole-run ADR-45 result cache stays inert on these runs
      # — `Runner#run_result_cacheable?` excludes `record_dependencies` / `analyze_only`.
      def incremental_cache_store(configuration, options, cache_root)
        return nil if options.fetch(:no_cache)

        Cache::Store.new(root: cache_root, max_bytes: configuration.cache_max_bytes)
      end

      # ADR-46 — the incremental-analysis acceptance gate. Runs a baseline analysis (recording cross-file dependencies),
      # then re-analyzes a representative subset of files and serves the rest from the per-file cache (the body tier),
      # and asserts the merged diagnostics are byte-identical to a full `--no-cache` analysis. A mismatch means the
      # incremental machinery would serve a stale — manufactured — diagnostic, the soundness failure this gate exists to
      # catch. Prints a one-line PASS (exit 0) or the differing diagnostics (exit 1).
      def run_verify_incremental(configuration, options, cache_root)
        # Both runs it compares would read no file and agree, so it would report OK (#4150).
        refused = refuse_unsupported_target(configuration)
        return refused if refused

        paths = @argv.empty? ? nil : @argv
        # ADR-85 WD1 — thread the store so the gate also asserts the cache-served producer path stays
        # byte-identical to the uncached full run (`verify_full_diagnostics` builds a nil-store runner).
        session = Analysis::IncrementalSession.new(
          configuration: configuration, paths: paths,
          cache_store: incremental_cache_store(configuration, options, cache_root)
        )
        session.baseline
        analyzed = session.analyzed_files

        # Every other file forms the re-analyzed subset, so the run exercises BOTH the subset-analysis path and the
        # cache-serving path.
        subset = analyzed.each_with_index.select { |_, index| index.even? }.map(&:first)
        incremental = session.reanalyze_subset(subset).map(&:to_h)
        full = verify_full_diagnostics(configuration, paths, collect_stats: options.fetch(:stats)).map(&:to_h)

        status = report_verify_incremental(incremental, full, subset_size: subset.size, total: analyzed.size,
                                                              format: options.fetch(:format))
        return status unless status.zero? && options.fetch(:verify_incremental_edits).positive?

        verify_edit_replays(session, configuration, paths, options)
      end

      # Issue #1967 — the partition check above re-analyses an unchanged tree, so every served row is still right and a
      # missing invalidation edge goes unseen. Here each of `--verify-incremental-edits` sampled files is edited through
      # an editor buffer (never on disk) by each of {Analysis::EditReplay.edits} — emptied, reduced to its
      # `class` / `module` skeleton, and (#2277) with one body statement dropped, at most
      # {Analysis::EditReplay::MAX_DROPS} times — and the warm recheck of the baseline
      # ({IncrementalSession#replay_edit}) must equal
      # a full analysis of the edited tree: a dependent the recheck failed to re-analyse is served from the baseline and
      # differs. A run in which every replay declined compared nothing, so it fails rather than report OK.
      def verify_edit_replays(session, configuration, paths, options)
        sample = edit_replay_sample(session.analyzed_files, options.fetch(:verify_incremental_edits))
        replayed = 0
        declined = 0
        sample.each do |path|
          edits = Source::ProjectParse.with_target(configuration.target_ruby) do
            Analysis::EditReplay.edits(File.read(path))
          end
          edits.each do |edit|
            incremental, full = replay_edit(session, configuration, paths, path, edit)
            next declined += 1 if incremental.nil?

            replayed += 1
            next if incremental == full

            return report_edit_replay_mismatch(path, edit, incremental, full)
          end
        end
        report_edit_replays(replayed, declined, options.fetch(:format))
      end

      def report_edit_replay_mismatch(path, edit, incremental, full)
        @err.puts("rigor: --verify-incremental FAILED — the recheck after #{edit.label} #{path} " \
                  "differs from a full run.")
        return report_verify_order_mismatch(incremental, full) if incremental.tally == full.tally

        report_verify_set_mismatch(incremental, full, header: false)
      end

      # `count` files spread evenly over the analysed list, so a small count still reaches both ends of it.
      def edit_replay_sample(analyzed, count)
        return analyzed if count >= analyzed.size

        Array.new(count) { |index| analyzed[index * analyzed.size / count] }
      end

      # The warm recheck's rows and a full run's, both with `path` replaced by `edit`; `[nil, nil]` when the recheck
      # declined.
      def replay_edit(session, configuration, paths, path, edit)
        Tempfile.create(["rigor-verify-edit-", ".rb"]) do |file|
          file.write(edit.source)
          file.close
          buffer = Analysis::BufferBinding.new(logical_path: path, physical_path: file.path)
          recheck = session.replay_edit(buffer)
          return [nil, nil] if recheck.nil?

          # `analyze_only:` with the buffer selects editor mode option B, a whole-project run reading the buffer at
          # its logical path; the buffer alone would analyse that one file.
          runner = Analysis::Runner.new(configuration: configuration, cache_store: nil, collect_stats: false,
                                        buffer: buffer, analyze_only: session.analyzed_files.to_set)
          full = paths ? runner.run(paths) : runner.run
          [recheck.diagnostics.map(&:to_h), full.diagnostics.map(&:to_h)]
        end
      end

      def report_edit_replays(replayed, declined, format)
        if replayed.zero? && declined.positive?
          @err.puts("rigor: --verify-incremental FAILED — every edit replay (#{declined}) declined, " \
                    "since the recheck would have been a full analysis, so no edit was compared.")
          return 1
        end

        line = "rigor: --verify-incremental OK — #{replayed} edits replayed (files emptied, reduced to their " \
               "class/module skeleton, and with a body statement dropped), every recheck matches full"
        line = "#{line}; #{declined} declined (the recheck would have been a full analysis)" if declined.positive?
        side_output(format).puts(line)
        0
      end

      # ADR-46 — cross-process incremental analysis (`--incremental`). Derives the global fingerprint cheaply (no RBS
      # env build), loads the disk snapshot, and on a fingerprint hit re-analyzes only the files changed since the last
      # run (plus their dependents), serving the rest from the snapshot; on a miss runs a full baseline. Persists the
      # updated snapshot for the next invocation. Diagnostics are identical to a full run (the `--verify-incremental`
      # gate enforces this); the win is skipping per-file inference for unchanged files.
      def run_incremental_check(configuration, options, cache_root, buffer = nil)
        require_relative "check_runner_factory"
        paths = @argv.empty? ? nil : @argv
        # `--no-cache` is a cold run that touches no persistent state: a nil fingerprint is the session's "uncomputable
        # inputs" signal, so it neither loads the snapshot, nor saves it, nor writes the run-result slot.
        fingerprint = if options.fetch(:no_cache)
                        nil
                      else
                        Cache::IncrementalSnapshot.fingerprint(
                          configuration: configuration, roots: paths || configuration.paths,
                          explain: options.fetch(:explain)
                        )
                      end
        snapshot = Cache::IncrementalSnapshot.new(root: cache_root, explain: options.fetch(:explain))
        store = incremental_cache_store(configuration, options, cache_root)
        session = Analysis::IncrementalSession.new(
          configuration: configuration, paths: paths,
          cache_store: store,
          # ADR-46 — thread the same worker-count precedence the standard `check` path uses
          # (CLI `--workers` > `RIGOR_RACTOR_WORKERS` > `parallel.workers:` > 0) so the recheck's closure
          # re-analysis parallelises; the fork pool marshals dependency records back so the graph is sound.
          workers: CheckRunnerFactory.resolve_workers(options, configuration),
          buffer: buffer, explain: options.fetch(:explain)
        )

        return run_editor_mode_option_b(session, snapshot, fingerprint, configuration, options) if buffer

        diagnostics, warm = session.run_incremental(snapshot: snapshot, fingerprint: fingerprint)
        # The banner's file count comes from the session's analyzed set, so no probe Runner is built just to size it.
        # A warm banner reports the recheck's own sets (#1526), which only the session knows.
        report_incremental_run(warm, session.analyzed_files.size, recheck: session.last_recheck)
        emit_incremental_fact_surface_notes(session)
        write_incremental_cache_stats(session, cache_root, store, options.fetch(:format)) if
          options.fetch(:cache_stats)

        write_incremental_result(diagnostics, configuration, options)
      end

      # #1526 — a warm banner says how many of the analysed files the recheck re-analysed, and why: `changed` is the
      # edited set, `added` / `removed` the structural delta, and the rest came from the snapshot. A run served from
      # the run-result slot has no recheck, which means nothing changed: every file is reused.
      def report_incremental_run(warm, file_count, recheck: nil)
        body = if warm
                 "warm — #{warm_recheck_summary(file_count, recheck)}"
               else
                 "cold — full analysis (#{pluralize(file_count, 'file')})"
               end
        @err.puts("rigor: --incremental #{body}")
      end

      # The warm clause. `file_count` is the analysed set M (the subset under a path argument); re-analysed files
      # are M minus the reused set, which includes files invalidated by inferred-parameter changes (ADR-67), not only
      # the edited closure. View templates are not in M: the recheck re-runs every one, so they are appended as their
      # own count rather than folded into the file counts.
      def warm_recheck_summary(file_count, recheck)
        reused = recheck ? recheck.reused.size : file_count
        # Current files are either reused or re-analysed (the recheck's `analyze_set`), so the count is taken from
        # the reused set rather than `affected`, which can also name files that were removed.
        analyzed = file_count - reused
        head = "re-analysed #{analyzed} of #{pluralize(file_count, 'file')}"
        head += " (#{change_counts(recheck).join(', ')})" if recheck && !change_counts(recheck).empty?
        head += reuse_clause(analyzed, reused)
        templates = recheck ? recheck.templates : 0
        templates.positive? ? "#{head}, plus #{pluralize(templates, 'view template')}" : head
      end

      def change_counts(recheck)
        { "changed" => recheck.changed.size, "added" => recheck.added.size, "removed" => recheck.removed.size }
          .filter_map { |label, count| "#{count} #{label}" if count.positive? }
      end

      def reuse_clause(analyzed, reused)
        return ", reused all" if analyzed.zero?

        reused.zero? ? "" : ", reused the rest"
      end

      def pluralize(count, noun)
        "#{count} #{count == 1 ? noun : "#{noun}s"}"
      end

      # The incremental tail, shared by the full path and the ADR-45 WD2 slot hit so a served run prints exactly
      # what the full path would. It is not the ordinary check's tail — no `config_warnings` block in the JSON,
      # no CI-detected annotations, no `--baseline-strict` verdict — which is why the hit cannot reuse that one.
      def write_incremental_result(diagnostics, configuration, options)
        result = apply_baseline_filter(Analysis::Result.new(diagnostics: diagnostics, stats: nil), configuration,
                                       options)
        write_result(result, options.fetch(:format), fail_on: options.fetch(:fail_on))
        !result.success? || fail_on_violation?(result.diagnostics, options) ? 1 : 0
      end

      # Editor mode option B (#146) — `--incremental` plus an editor buffer. The whole project is in scope with
      # the buffer substituted for one file: the buffer's logical path and its dependents re-analyse, every
      # other file is served from the snapshot. Before this, the two flags together silently ignored the
      # buffer and analysed the file on disk, which is a wrong answer rather than a missing feature.
      #
      # The session never saves — the buffer's bytes exist only in the editor — so there is no warm state to
      # build up. That is why a snapshot it cannot reuse means falling back to option A (single-file scope,
      # the pre-#146 behaviour) instead of running a baseline that would repeat on the next keystroke. The
      # note tells the user how to get option B: warm the snapshot with a plain `rigor check --incremental`.
      def run_editor_mode_option_b(session, snapshot, fingerprint, configuration, options)
        result = session.run_buffer_recheck(snapshot: snapshot, fingerprint: fingerprint)
        if result.nil?
          if options.fetch(:no_cache)
            @err.puts("rigor: --no-cache skips the incremental snapshot, so the buffer is analysed on its own " \
                      "(no whole-project editor mode).")
          else
            @err.puts("rigor: --incremental has no reusable snapshot for this project; analysing the buffer " \
                      "alone (run `rigor check --incremental` once to enable whole-project editor mode).")
          end
          return nil
        end

        @err.puts("rigor: --incremental editor mode — re-analysed #{result.affected.size} file(s), " \
                  "#{result.reused.size} served from cache")
        emit_incremental_fact_surface_notes(session)
        filtered = apply_baseline_filter(
          Analysis::Result.new(diagnostics: result.diagnostics, stats: nil), configuration, options
        )
        write_result(filtered, options.fetch(:format), fail_on: options.fetch(:fail_on))
        !filtered.success? || fail_on_violation?(filtered.diagnostics, options) ? 1 : 0
      end

      # ADR-88 WD1 — a one-line stderr note when the plugin fact surface (an ADR-9 fact, an ADR-60 producer
      # value, or an `incremental_state_fingerprint` hook) forced a full run: either it CHANGED since the
      # snapshot (a Sorbet sig edit, a schema change) or a plugin is opaque to the fingerprint (a full run every
      # invocation): it contributes types and declares NO fingerprint surface, or a value it declares cannot be
      # digested. Each opaque plugin's reason is worded per {PluginFactFingerprint::OpaqueReason}, and an
      # undigestible value is named. Both are the sound direction; the note explains why a recheck was not warm.
      def emit_incremental_fact_surface_notes(session)
        reasons = session.opaque_reasons
        surfaceless = reasons.keys.select { |id| reasons.fetch(id).kind == :no_surface }.sort
        unless surfaceless.empty?
          many = surfaceless.size > 1
          @err.puts("rigor: --incremental plugin#{'s' if many} #{surfaceless.join(', ')} " \
                    "contribute#{'s' unless many} call-site types with no incremental fingerprint surface; " \
                    "the snapshot cannot be reused (full analysis every run).")
        end
        reasons.each do |id, reason|
          next if reason.kind == :no_surface

          @err.puts("rigor: --incremental #{reason.describe(id)}; the snapshot cannot be reused " \
                    "(full analysis every run).")
        end
        if session.fact_store_unreadable?
          @err.puts("rigor: --incremental the plugin fact store could not be read; the snapshot cannot be reused " \
                    "(full analysis every run).")
        end
        return unless session.fact_surface_invalidated? && !session.opaque_fact_surface?

        @err.puts("rigor: --incremental plugin fact surface changed since the snapshot; ran a full analysis.")
      end

      # ADR-88 WD1 — `--incremental --cache-stats` surfaces the on-disk cache inventory (as a plain `check`
      # does) plus the fact-surface status line, so an operator can see whether a full run was fact-surface
      # driven. The plain `check` cache-stats path is bypassed by the incremental short-circuit, so it is
      # emitted here.
      def write_incremental_cache_stats(session, cache_root, store, format)
        write_cache_stats(cache_root, store, format)
        status =
          if session.opaque_fact_surface?
            verdicts = session.opaque_reasons.map { |id, reason| "#{id}: #{reason.summary}" }
            verdicts << "fact store: could not be read" if session.fact_store_unreadable?
            "opaque (#{verdicts.join('; ')})"
          elsif session.fact_surface_invalidated?
            "changed — snapshot invalidated"
          else
            "unchanged"
          end
        side_output(format).puts("  plugin fact surface: #{status}")
      end

      def verify_full_diagnostics(configuration, paths, collect_stats: true)
        runner = Analysis::Runner.new(configuration: configuration, cache_store: nil, collect_stats: collect_stats)
        (paths ? runner.run(paths) : runner.run).diagnostics
      end

      # Issue #1542 — the rows are compared as a multiset over every field each row carries, so two rows that tie on
      # the sort key but differ in severity, or a duplicated row, are a set mismatch and never a silent 0/0. Only when
      # the multisets agree is the order compared, and an order mismatch is reported as its own failure, with the first
      # index at which the two lists diverge, so a set regression and an order regression stay distinguishable.
      #
      # The OK line follows the same rule as the other side outputs (#493) — stdout under `text`, stderr
      # under a machine format. The FAILED branch below has always gone to stderr: it is a failure
      # report, and a run that produced one has no valid document to protect anyway.
      def report_verify_incremental(incremental, full, subset_size:, total:, format: "text")
        return report_verify_set_mismatch(incremental, full) unless incremental.tally == full.tally
        return report_verify_order_mismatch(incremental, full) unless incremental == full

        side_output(format).puts("rigor: --verify-incremental OK — incremental " \
                                 "(#{subset_size}/#{total} files re-analyzed, rest from cache) " \
                                 "matches full (#{full.size} diagnostics)")
        0
      end

      # The rows one side has more of than the other, counted by multiplicity: [x, x, y] against [x, y, y] has one
      # extra x on the left and one extra y on the right.
      def multiset_difference(left, right)
        budget = right.tally
        left.reject do |row|
          next false unless budget.fetch(row, 0).positive?

          budget[row] -= 1
          true
        end
      end

      def report_verify_set_mismatch(incremental, full, header: true)
        only_incremental = multiset_difference(incremental, full)
        only_full = multiset_difference(full, incremental)
        @err.puts("rigor: --verify-incremental FAILED — incremental and full diagnostics differ.") if header
        @err.puts("  incremental-only: #{only_incremental.size}, full-only: #{only_full.size}")
        (only_incremental + only_full).first(10).each do |hash|
          @err.puts("    #{diagnostic_location(hash)}")
        end
        1
      end

      def report_verify_order_mismatch(incremental, full)
        index = (0...incremental.size).find { |i| incremental[i] != full[i] }
        @err.puts("rigor: --verify-incremental FAILED — same set, different order.")
        @err.puts("  incremental and full report the same #{full.size} diagnostics in a different order; " \
                  "first divergence at index #{index}:")
        @err.puts("    incremental: #{diagnostic_location(incremental[index])}")
        @err.puts("    full:        #{diagnostic_location(full[index])}")
        1
      end

      # Severity, source family and the optional fields a row may carry, so two rows that differ only in one of them
      # never print as the same line.
      def diagnostic_location(hash)
        extra = %w[receiver_type method_name project_definition_site].filter_map do |key|
          " #{key}=#{hash[key]}" if hash.key?(key)
        end
        "#{hash['path']}:#{hash['line']}:#{hash['column']}: #{hash['severity']} [#{hash['rule']}] " \
          "(#{hash['source_family']}) #{hash['message']}#{extra.join}"
      end

      # ADR-22 slice 5 — the `--baseline-strict` CI gate. When the flag is set, ANY baseline drift fails the run — not
      # only excess drift (a bucket over threshold, which already fails via the surfaced diagnostics) but also DEFICIT
      # drift (`actual < count`: the baseline has grown looser than the code and should be regenerated). A no-op, with a
      # stderr note, when no baseline is active — the flag never implicitly loads a baseline the config did not name
      # (WD2).
      def baseline_strict_violation?(raw_diagnostics, configuration, options)
        return false unless options.fetch(:baseline_strict)

        path = resolve_baseline_path(configuration, options)
        if path.nil?
          @err.puts("rigor: --baseline-strict given but no baseline is active; nothing to gate.")
          return false
        end

        baseline = Analysis::Baseline.load(path, project_root: Dir.pwd)
        return false if baseline.nil? || baseline.empty?

        drifted = baseline.audit(raw_diagnostics).reject { |row| row.status == :within }
        return false if drifted.empty?

        report_strict_drift(drifted, path)
        true
      rescue Analysis::Baseline::LoadError => e
        @err.puts("rigor: baseline load failed: #{e.message} (--baseline-strict gate skipped)")
        false
      end

      def report_strict_drift(rows, path)
        @err.puts("rigor: --baseline-strict — #{rows.size} bucket(s) drifted from #{path}:")
        rows.sort_by { |r| [r.bucket.file, r.bucket.rule] }.each do |row|
          delta = row.delta.positive? ? "+#{row.delta}" : row.delta.to_s
          @err.puts("  #{row.bucket.file}  [#{row.bucket.rule}]  " \
                    "#{row.bucket.count} → #{row.actual_count}  (Δ#{delta}, #{row.status})")
        end
        @err.puts("rigor: run `rigor baseline regenerate` to refresh the baseline.")
      end

      # ADR-22 — apply the baseline filter as the LAST step of the diagnostic pipeline (after `# rigor:disable`,
      # `severity_profile`, etc. — WD6). Resolution order follows WD2 (b):
      #
      #   1. --no-baseline on the CLI → no baseline.
      #   2. --baseline=PATH on the CLI → load that path.
      #   3. .rigor.yml's `baseline: <path>` → load that path.
      #   4. otherwise → no baseline.
      #
      # When the path resolves and loads successfully, the filter replaces `result.diagnostics` with the surfaced set
      # and writes a one-line summary to stderr (WD7) when any diagnostics were silenced. Load failures emit a warning
      # to stderr and fall through to "no baseline" (graceful degradation).
      def apply_baseline_filter(result, configuration, options)
        path = resolve_baseline_path(configuration, options)
        return result if path.nil?

        baseline = Analysis::Baseline.load(path, project_root: Dir.pwd)
        return result if baseline.nil?

        surfaced, silenced_count = baseline.filter(result.diagnostics)
        report_baseline_summary(silenced_count, path) if silenced_count.positive?
        Analysis::Result.new(diagnostics: surfaced, stats: result.stats)
      rescue Analysis::Baseline::LoadError => e
        @err.puts("rigor: baseline load failed: #{e.message} (continuing without baseline)")
        result
      end

      # WD2 (b) — resolve effective baseline path.
      def resolve_baseline_path(configuration, options)
        cli_value = options.fetch(:baseline)
        case cli_value
        when false then nil # --no-baseline
        when :unset then configuration.baseline_path # fall through to config
        else cli_value # --baseline=PATH
        end
      end

      def report_baseline_summary(silenced_count, baseline_path)
        @err.puts("rigor: #{silenced_count} diagnostic(s) silenced by baseline #{baseline_path}")
      end

      # The primary check run, routed through the shared {CheckInvocation} entry point so `rigor doctor` and
      # `rigor skill describe --deep` reach a result through this exact path rather than re-deriving it (#148).
      # Required lazily for the reason the old inline `CheckRunnerFactory.build` was: it pulls the inference engine,
      # and ADR-87 WD4's cache-hit fast path must reach its verdict without it.
      def invoke_check(configuration:, options:, buffer:, cache_root:)
        require_relative "check_invocation"
        CheckInvocation.run(
          configuration: configuration, options: options,
          buffer: buffer, cache_root: cache_root,
          paths: @argv.empty? ? nil : @argv
        )
      end

      def parse_check_options
        options = {
          config: nil,
          format: "text",
          explain: false,
          cache_stats: false,
          clear_cache: false,
          no_cache: false,
          stats: true,
          # ADR-15 Phase 4c — when nil, falls back to `RIGOR_RACTOR_WORKERS` then `.rigor.yml` `parallel.workers:` then
          # 0 (sequential). See `CheckRunnerFactory.resolve_workers` for the precedence chain.
          workers: nil,
          tmp_file: nil,
          instead_of: nil,
          # ADR-22 — baseline filter. `:unset` means "fall through to `.rigor.yml`'s `baseline:` key"; a String
          # overrides the config; `false` (from `--no-baseline`) suppresses any baseline that the config might name.
          baseline: :unset,
          # ADR-22 slice 5 — `--baseline-strict` CI gate: fail the run on any baseline drift, in either direction.
          baseline_strict: false,
          # Issue #812 — `--fail-on=SEVERITY` raises the exit-status bar: the run exits non-zero when a
          # diagnostic AT OR ABOVE this severity survives baseline filtering and severity resolution, not only
          # on `:error` (today's default and behaviour). See `FAIL_ON_RANK`.
          fail_on: :error,
          # ADR-32 WD10 carry-over — `--treat-all-as-inline-rbs` forces the `rigor-rbs-inline` plugin into the loaded
          # plugin set with `require_magic_comment: false` so a single ad-hoc `rigor check` invocation treats every
          # analysed file as inline-RBS without the user editing `.rigor.yml`. Intended for single-file / ad-hoc CI use;
          # ordinary projects should configure the plugin in `.rigor.yml`.
          treat_all_as_inline_rbs: false,
          # ADR-46 — the incremental-analysis acceptance gate. Runs a baseline analysis, re-analyzes a subset and serves
          # the rest from the per-file cache, and asserts the merged diagnostics are byte-identical to a full
          # `--no-cache` run. Exits non-zero on any mismatch. Off by default.
          verify_incremental: false,
          # Issue #1967 — the number of files `--verify-incremental` replays an edit on (each emptied through an editor
          # buffer) after the partition check. 0 replays none.
          verify_incremental_edits: 0,
          # ADR-46 — cross-process incremental analysis. With a disk snapshot of the prior run's per-file diagnostics +
          # dependency graph, re-analyzes only the changed closure and serves the rest from the snapshot. Off by
          # default.
          incremental: false,
          # ADR-51 WD7 — CI auto-detection. When the default `text` format is in effect and a first-class CI is detected
          # (GitHub Actions / TeamCity), also emit that platform's native annotations on top of the human output; for
          # GitLab / reviewdog-routed CIs, print a one-line hint. On by default; `--no-ci-detect` (or
          # `RIGOR_CI_DETECT=0`) disables it.
          ci_detect: true,
          # ADR-50 § WD2 — the `--bleeding-edge[=ids]` / `--no-bleeding-edge` CLI mirror of the `bleeding_edge:` config
          # key. `:unset` means "no flag — use the configured selection"; `true` adopts the whole overlay, `false`
          # adopts none, and an Array of ids adopts only those (see `apply_bleeding_edge_override`).
          bleeding_edge: :unset,
          # ADR-103 WD1 / #385 — the effect-policy audit switch. Judges `effect.envelope-exceeded` as if
          # `effects.tolerated:` were empty, so a project can see what its discharge policy is hiding
          # without editing the policy. Judgment-time only: the run, its collection and its cache identity
          # are identical either way.
          no_tolerated_effects: false,
          # Type-precision coverage block. Off by default — it is a second precision pass over the analyzed files (the
          # same scan `rigor coverage` runs), so it is opt-in to keep the default check path's cost unchanged. When set,
          # `--format json` gains a `coverage` object (scan_files + precision tiers) and the text output prints a
          # one-line coverage summary.
          coverage: false
        }
        option_parser(options).parse!(@argv)
        options
      end

      # Surfaces the class of mistake where a configured value resolves to nothing — a typo'd or moved
      # `signature_paths:` / bundler / collection path, an unknown `libraries:` name, an inert `disable:` /
      # `severity_overrides:` rule id ({ConfigAudit}). The loader filters each one silently, and the downstream symptom
      # is confusing: missing signatures turn calls into high-confidence `call.undefined-method` firings, and an
      # unrecognised suppression token leaves the rule firing as if the line were never written — so a one-character
      # mistake can read as hundreds of real errors. Each finding is emitted to STDERR (a warning, not a hard error —
      # partial / optional bundles are a valid setup) and the returned list rides into the `--format=json` payload under
      # `config_warnings` so CI and framework consumers can assert on it. The audits only fire on explicit,
      # working-setup-safe signals (see {ConfigAudit}).
      def warn_unresolved_config(configuration)
        warnings = ConfigAudit.warnings(configuration)
        warnings.each { |warning| @err.puts("rigor: #{warning.message}") }
        warnings
      end

      # ADR-32 WD10 carry-over — wraps `Configuration.load` so the CLI's `--treat-all-as-inline-rbs` flag can inject a
      # `rigor-rbs-inline` plugin entry with `require_magic_comment: false` into the loaded plugin set. Re-runs the
      # include-aware YAML load and applies the injection before `Configuration.new` so the new entry follows the normal
      # coercion path. A pre-existing `rigor-rbs-inline` entry (by gem name or `id: rbs-inline`) is removed first so the
      # synthesised entry's `require_magic_comment: false` wins unconditionally.
      def load_check_configuration(options)
        return Configuration.load(options.fetch(:config)) unless options.fetch(:treat_all_as_inline_rbs)

        path = options.fetch(:config) || Configuration.discover
        config_file = path && File.exist?(path) ? path : nil
        data = config_file ? Configuration.load_with_includes(config_file) : {}
        # ADR-103 WD15 — captured before `DEFAULTS.merge` below folds "no `effects:` key" and "`effects:
        # {}`" into the same value; see `Configuration.load`'s identical capture.
        effects_key_present = data.key?("effects")
        target_ruby_key_present = data.key?("target_ruby")
        data = data.dup
        data["plugins"] = inject_treat_all_as_inline_rbs(Array(data["plugins"]))
        Configuration.new(Configuration::DEFAULTS.merge(data), effects_key_present, target_ruby_key_present)
                     .with_exclude_base(config_file && File.dirname(config_file))
                     .with_config_path(config_file)
      end

      # ADR-50 § WD2 — applies the `--bleeding-edge[=ids]` / `--no-bleeding-edge` CLI selection over the configured
      # `bleeding_edge:` value, mirroring the CLI-over-config precedence `--workers` and `--no-cache` follow. `:unset`
      # (no flag) leaves the loaded configuration untouched; any other value is normalised by
      # {Configuration#with_bleeding_edge}, so the two `SeverityProfile.resolve` sites (and the worker path, which
      # receives the whole frozen Configuration) see the run's selection.
      def apply_bleeding_edge_override(configuration, options)
        selection = options.fetch(:bleeding_edge)
        return configuration if selection == :unset

        configuration.with_bleeding_edge(selection)
      end

      def inject_treat_all_as_inline_rbs(entries)
        # Single-homed with the WD2 auto-wire gate (`Configuration.rbs_inline_plugin_entry?`) so the flag and
        # the default agree on what "already listed" means; a pre-existing entry is removed so this one's
        # `require_magic_comment: false` wins unconditionally.
        filtered = entries.reject { |entry| Configuration.rbs_inline_plugin_entry?(entry) }
        filtered + [{
          "gem" => "rigor-rbs-inline",
          "id" => "rbs-inline",
          "config" => { "require_magic_comment" => false }
        }]
      end

      def handle_clear_cache(cache_root, format)
        out = side_output(format)
        if File.directory?(cache_root)
          FileUtils.rm_rf(cache_root)
          out.puts("Cleared cache: #{cache_root}")
        else
          out.puts("Cache already empty: #{cache_root}")
        end
      end

      # Issue #1529 — reads the run's peak RSS straight after the analysis, before coverage or any output, so the
      # figure the summary prints (and the JSON `stats` block carries) covers the analysis alone. A nil `stats`
      # (`--no-stats`, or a run served from a cache) reads nothing.
      def settle_run_stats(stats)
        stats&.peak_rss_bytes
      end

      # Emits the {Analysis::RunStats} summary to STDERR so it doesn't interleave with the diagnostic stream (text or
      # JSON) on STDOUT. JSON consumers can pipe stdout cleanly; interactive users still see the summary on their tty.
      def write_run_stats(stats)
        @err.puts("")
        stats.format(@err)
      end

      # Opt-in developer diagnostics printed after the run: the inference-cutoff trace (RIGOR_BUDGET_TRACE) and the
      # heap-attribution profile (RIGOR_HEAP_PROFILE). Each gates itself, so this is a no-op on a normal run.
      def write_trace_appendices
        write_budget_trace
        write_heap_profile
      end

      # Dumps the opt-in inference-cutoff counters (RIGOR_BUDGET_TRACE). These are the hard-coded "budget" guards that
      # silently degrade to `Dynamic[top]` / a fallback bound — counting them shows where inference actually stopped.
      # Process-global counters: meaningful only on a single-process run (`--workers 0`), since they do not cross fork
      # boundaries.
      def write_budget_trace
        return unless Inference::BudgetTrace.enabled?

        counts = Inference::BudgetTrace.snapshot
        @err.puts("")
        @err.puts("Inference cutoffs (RIGOR_BUDGET_TRACE; --workers 0 for an exact count)")
        @err.puts("  recursion-guard hits:      #{counts[Inference::BudgetTrace::RECURSION_GUARD]}")
        @err.puts("  ancestor-walk-limit hits:  #{counts[Inference::BudgetTrace::ANCESTOR_WALK_LIMIT]}")
        @err.puts("  hkt-fuel-exhausted hits:   #{counts[Inference::BudgetTrace::HKT_FUEL_EXHAUSTED]}")
        @err.puts("  recursion-unroll-fuel hits: #{counts[Inference::BudgetTrace::RECURSION_UNROLL_FUEL]}")
        @err.puts("  recursion-fixpoint-cap hits: #{counts[Inference::BudgetTrace::RECURSION_FIXPOINT_CAP]}")
        @err.puts("  block-writeback-cap hits:  #{counts[Inference::BudgetTrace::BLOCK_WRITEBACK_CAP]}")
        @err.puts("  callee-chain-cap hits:     #{counts[Inference::BudgetTrace::CALLEE_CHAIN_CAP]}")
        write_budget_distributions
        write_memo_profile(counts)
      end

      # Dumps the ADR-57 return-memo profile (WD0). Entries / hit rate / body evals / the non-store split, then
      # the top signatures by body-eval count with their distinct-memo-key counts — the evidence for choosing
      # between a finalization-aware taint gate and memo-key normalization. `--workers 0` for exact counts.
      def write_memo_profile(counts)
        bt = Inference::BudgetTrace
        hits = counts[bt::MEMO_HITS]
        misses = counts[bt::MEMO_MISSES]
        consults = hits + misses
        rate = consults.positive? ? format("%.1f%%", 100.0 * hits / consults) : "n/a"
        @err.puts("")
        @err.puts("Return-memo profile (RIGOR_BUDGET_TRACE; --workers 0 for an exact count)")
        @err.puts("  infer entries:   #{counts[bt::MEMO_ENTRIES]}")
        @err.puts("  memo consults:   #{consults}  (hits #{hits} / misses #{misses}; hit rate #{rate})")
        @err.puts("  body evals:      #{counts[bt::MEMO_BODY_EVALS]}")
        @err.puts("  non-stored:      on-stack #{counts[bt::MEMO_REFUSE_ON_STACK]}  " \
                  "unroll-in-flight #{counts[bt::MEMO_REFUSE_UNROLL]}  " \
                  "transient-tainted #{counts[bt::MEMO_REFUSE_TRANSIENT]}")
        write_memo_signature_table
      end

      # Top 15 signatures by body-eval (compute) count, each with its distinct-memo-key count — a signature
      # whose distinct-key count dwarfs its evals is arg-granularity thrash (the key-normalization candidate).
      def write_memo_signature_table
        bt = Inference::BudgetTrace
        evals = bt.distribution(bt::MEMO_BODY_EVAL_BY_SIGNATURE)
        return if evals.empty?

        keys = bt.distribution(bt::MEMO_DISTINCT_KEY_BY_SIGNATURE)
        @err.puts("  top signatures by body-eval count (evals / distinct-keys / signature):")
        evals.sort_by { |sig, n| [-n, sig] }.first(15).each do |sig, n|
          @err.puts("    #{n.to_s.rjust(8)}  #{keys.fetch(sig, 0).to_s.rjust(6)}  #{sig}")
        end
      end

      # Dumps the read-only size distributions (ADR-41 Slice 2a). These observe how large unions actually get, with no
      # cap enforced — the data the `union_size` budget default should be chosen from. The `over` thresholds bracket the
      # TypeProf prior (10) and Rigor's spec default (24).
      def write_budget_distributions
        summary = Inference::BudgetTrace.summarize(Inference::BudgetTrace::UNION_ARITY, over: [10, 24, 40])
        pct = summary[:percentiles]
        @err.puts("  union arity:  n=#{summary[:count]} max=#{summary[:max]} " \
                  "p50=#{pct[:p50]} p90=#{pct[:p90]} p99=#{pct[:p99]}")
        over = summary[:over]
        @err.puts("    unions ≥10: #{over[10]}  ≥24: #{over[24]}  ≥40: #{over[40]}")
      end

      # Dumps a live-heap class breakdown (RIGOR_HEAP_PROFILE) — retained objects by class after a forced GC, ranked by
      # total memsize. The tool for attributing where the analyzer's resident memory goes (ADR-41 Slice 2b): it answers
      # whether the heap is type carriers, RBS objects, Prism nodes, or fact-store Hashes/Strings. Walking the whole
      # heap is slow — a dev probe, not a normal diagnostic. Run single-process (`--workers 0`) so the parent heap is
      # the analysis heap; the gem is required lazily so a normal run never loads it.
      def write_heap_profile
        return if ENV["RIGOR_HEAP_PROFILE"].to_s.empty?

        by_class, total = tally_live_heap
        @err.puts("")
        @err.puts("Heap profile (RIGOR_HEAP_PROFILE; live objects after GC, by class)")
        @err.puts("  total tracked: #{heap_mb(total)} across #{by_class.size} classes")
        by_class.sort_by { |_, (_, bytes)| -bytes }.first(30).each do |name, (count, bytes)|
          @err.puts("  #{heap_mb(bytes).rjust(10)}  #{count.to_s.rjust(9)} obj  #{name}")
        end
        write_string_allocation_sites
      end

      # Loads the analysis-path dependencies lazily (so non-check commands stay light) and starts heap-allocation
      # tracing if requested, before any analysis object is allocated.
      def load_check_dependencies
        require_relative "../analysis/runner"
        require_relative "../analysis/buffer_binding"
        require_relative "../cache/store"
        start_heap_trace_if_requested
      end

      # Starts allocation tracing (RIGOR_HEAP_TRACE) as early as possible so the heap profile can attribute retained
      # Strings to their allocation `file:line`. Very high overhead — run on a small file subset only.
      def start_heap_trace_if_requested
        return if ENV["RIGOR_HEAP_TRACE"].to_s.empty?

        require "objspace"
        ObjectSpace.trace_object_allocations_start
      end

      # When RIGOR_HEAP_TRACE is on, groups the live String objects by their allocation site (`sourcefile:sourceline`)
      # and prints the top sites by count — pinpointing which engine code retains the millions of strings that dominate
      # the large-app heap (ADR-41 Slice 2b). Strings allocated before tracing started report `(pre-trace)`.
      def write_string_allocation_sites
        return if ENV["RIGOR_HEAP_TRACE"].to_s.empty?

        by_site = Hash.new(0)
        ObjectSpace.each_object(String) do |str|
          file = ObjectSpace.allocation_sourcefile(str)
          line = ObjectSpace.allocation_sourceline(str)
          by_site[file ? "#{file}:#{line}" : "(pre-trace)"] += 1
        end
        @err.puts("")
        @err.puts("  String allocation sites (top 25 by live count)")
        by_site.sort_by { |_, n| -n }.first(25).each do |site, n|
          @err.puts("  #{n.to_s.rjust(9)}  #{site}")
        end
      end

      # Walks the whole live heap (after a forced GC) and tallies `{class_name => [count, memsize]}` plus the grand
      # total. Returns `[by_class, total]`. Slow — a dev probe only.
      def tally_live_heap
        require "objspace"
        GC.start
        by_class = Hash.new { |h, k| h[k] = [0, 0] }
        total = 0
        ObjectSpace.each_object do |obj|
          size = ObjectSpace.memsize_of(obj)
          entry = by_class[heap_class_name(obj)]
          entry[0] += 1
          entry[1] += size
          total += size
        end
        [by_class, total]
      end

      def heap_class_name(obj)
        klass = Object.instance_method(:class).bind_call(obj)
        klass.name || klass.inspect
      rescue StandardError
        "(unknown)"
      end

      def heap_mb(bytes)
        Kernel.format("%.1f MB", bytes / 1_048_576.0)
      end

      def write_cache_stats(cache_root, runtime_store, format)
        inv = Cache::Store.disk_inventory(root: cache_root)
        out = side_output(format)

        out.puts("")
        out.puts("Cache (root: #{inv.fetch(:root)})")
        schema = inv.fetch(:schema_version)
        out.puts("  schema_version: #{schema.nil? ? 'absent' : schema}")
        write_disk_inventory(inv, out)
        write_runtime_stats(runtime_store, out) if runtime_store
      end

      def write_disk_inventory(inv, out)
        if inv.fetch(:total_entries).zero?
          out.puts("  (empty)")
          return
        end

        out.puts("  #{inv.fetch(:total_entries)} entries, #{format_bytes(inv.fetch(:total_bytes))}")
        inv.fetch(:producers).each do |producer|
          bytes = format_bytes(producer.fetch(:bytes))
          out.puts("    #{producer.fetch(:id)}: #{producer.fetch(:entries)} entries, #{bytes}")
        end
      end

      def write_runtime_stats(store, out)
        stats = store.stats
        hits = stats.fetch(:hits)
        misses = stats.fetch(:misses)
        writes = stats.fetch(:writes)
        out.puts("  this run: #{hits} #{plural(hits, 'hit')}, " \
                 "#{misses} #{plural(misses, 'miss', 'misses')}, " \
                 "#{writes} #{plural(writes, 'write')}")
        stats.fetch(:by_producer).each do |id, counts|
          out.puts("    #{id}: #{counts.fetch(:hits)} #{plural(counts.fetch(:hits), 'hit')}, " \
                   "#{counts.fetch(:misses)} #{plural(counts.fetch(:misses), 'miss', 'misses')}, " \
                   "#{counts.fetch(:writes)} #{plural(counts.fetch(:writes), 'write')}")
        end
      end

      def plural(count, singular, plural = "#{singular}s")
        count == 1 ? singular : plural
      end

      def format_bytes(bytes)
        return "#{bytes} B" if bytes < 1024
        return format("%.1f KiB", bytes / 1024.0) if bytes < 1024 * 1024

        format("%.1f MiB", bytes / (1024.0 * 1024.0))
      end

      # Where a human-readable side output goes (#493).
      #
      # `--format text` is prose already, so an extra block after the diagnostics is just more prose. Every
      # other format is a machine contract — a SARIF document a code-scanning upload parses, a Checkstyle
      # or JUnit XML tree, a GitLab Code Quality array — and appending `Cache (root: …)` to it produces a
      # document the consumer rejects. Measured: all seven non-text formats were corrupted by
      # `--cache-stats`, and JSON / SARIF / GitLab failed to parse at all.
      #
      # The information is not dropped, because it is what the user asked for by passing the flag; it moves
      # to stderr, which is where this command already routes everything it says about a run rather than
      # about the code.
      def side_output(format)
        format == "text" ? @out : @err
      end

      def write_result(result, format, coverage: nil, config_warnings: [], fail_on: :error)
        case format
        when "json"
          payload = enrich_json(result.to_h)
          # Issue #812 — the exit code can be stricter than `payload["success"]` (which stays the `:error`-only
          # reading `Result#success?` always gave, per the other consumers already reading it); a JSON
          # consumer that wants to know WHY a run exited non-zero reads this alongside it rather than
          # re-deriving `--fail-on`'s value from the invocation.
          payload["fail_on"] = fail_on.to_s
          payload["coverage"] = coverage_payload(coverage) if coverage
          payload["config_warnings"] = config_warnings.map(&:to_h) unless config_warnings.empty?
          @out.puts(JsonText.pretty(JsonDocument.stamp(payload)))
        when "text"
          write_text_result(result)
          write_coverage_summary(coverage) if coverage
        when ->(fmt) { CLI::DiagnosticFormats.supports?(fmt) }
          # ADR-51 — CI-native renderings (SARIF / GitHub Actions commands / GitLab Code Quality). The `github` form is
          # empty when there are no diagnostics; the JSON forms always carry a document.
          output = CLI::DiagnosticFormats.render(result, format)
          @out.puts(output) unless output.empty?
        else
          raise OptionParser::InvalidArgument, "unsupported format: #{format}"
        end
      end

      # Runs the type-precision scan (`--coverage`) over the same file set the check analyzed and returns a
      # `CoverageReport`, or nil when the flag is off. It is a second pass — the same scan `rigor coverage` runs, reused
      # via {CoverageScan} — so it is opt-in to keep the default check path's cost unchanged.
      def compute_coverage(runner, configuration, options)
        return nil unless options.fetch(:coverage)
        # The run has already reported an unsupported `target_ruby`, and the scan's own parse would raise on it (#4150).
        return nil unless Source::ProjectParse.supported?(configuration.target_ruby)

        require_relative "coverage_scan"
        files = @argv.empty? ? runner.analysis_file_set : runner.analysis_file_set(@argv)
        CoverageScan.precision_report(files: files, configuration: configuration)
      end

      # The `coverage` block embedded in `--format json`. Mirrors the `summary` of `rigor coverage --format json` (the
      # same vocabulary — `precise_ratio`, not a separate `typed_ratio`) plus `scan_files`, so a consumer reads one
      # stream to learn both what fired and how much of the analyzed surface Rigor could type.
      def coverage_payload(report)
        {
          "scan_files" => report.files.size - report.parse_errors.size,
          "parse_errors" => report.parse_errors.size,
          "expressions_typed" => report.grand_total,
          "precise_count" => report.precise_count,
          "precise_ratio" => report.precision_ratio.round(4),
          "dynamic_opaque_count" => report.opaque_count,
          "dynamic_opaque_ratio" => report.opaque_ratio.round(4)
        }
      end

      def write_coverage_summary(report)
        files = report.files.size - report.parse_errors.size
        pct = (report.precision_ratio * 100).round(1)
        @out.puts("Type coverage: #{files} file(s), #{pct}% precise " \
                  "(#{report.precise_count}/#{report.grand_total} expressions). " \
                  "Run `rigor coverage` for the full per-file / per-tier breakdown.")
      end

      # Adds the per-rule `evidence_tier` and `documentation_url` fields to each diagnostic in the `--format json`
      # payload. Both are pure functions of the rule id (the rule catalogue, ADR-61 / the 2026-06-15 feedback §4 +
      # §5.1), so they enrich the presentation layer here rather than threading through every diagnostic construction
      # site. Only built-in rules carry catalogue metadata; plugin / `rbs_extended` / parse-error diagnostics are left
      # untouched (they host their own documentation and confidence).
      def enrich_json(payload)
        Array(payload["diagnostics"]).each do |diag|
          next unless diag["source_family"] == Analysis::Diagnostic::DEFAULT_SOURCE_FAMILY.to_s

          rule = diag["rule"]
          next unless rule

          tier = Analysis::RuleCatalog.evidence_tier(rule)
          diag["evidence_tier"] = tier.to_s if tier
          url = Analysis::RuleCatalog.documentation_url(rule)
          diag["documentation_url"] = url if url
        end
        payload
      end

      # ADR-51 WD7 — CI auto-detection. Only augments the default human (`text`) output: an explicit `--format` means
      # the caller is in control and is left untouched. For a first-class stdout-native CI (GitHub Actions / TeamCity)
      # the platform's annotations are emitted on top of the text output (so the human log AND the inline surface both
      # appear, like PHPStan's CI-detecting table formatter). For GitLab (native but artifact-based) and the
      # reviewdog-routed CIs, a one-line hint goes to stderr — but only when there are diagnostics, so a clean run stays
      # quiet.
      def emit_ci_detected_output(result, options)
        return unless options.fetch(:ci_detect)
        return unless options.fetch(:format) == "text"

        platform = CiDetector.detect
        return if platform.nil?

        if platform.native_stdout?
          output = CLI::DiagnosticFormats.render(result, platform.format)
          @out.puts(output) unless output.empty?
        elsif !result.success? || result.diagnostics.any?
          @err.puts(ci_detected_hint(platform))
        end
      end

      def ci_detected_hint(platform)
        tail = "see `rigor skill rigor-ci-setup`"
        if platform.native_artifact?
          "rigor: #{platform.name} detected — for the inline report run " \
            "`rigor check --format #{platform.format}` and publish it as the platform's report artifact (#{tail})."
        else
          "rigor: #{platform.name} detected — Rigor has no native format for it; pipe " \
            "`rigor check --format checkstyle` through reviewdog, or use `--format junit` (#{tail})."
        end
      end

      # Text output adds a one-line summary so users see the diagnostic-count immediately. The summary distinguishes the
      # success and failure cases and reports the affected file count for failures.
      def write_text_result(result)
        result.diagnostics.each { |diagnostic| @out.puts(diagnostic) }

        if result.success?
          @out.puts("No diagnostics") if result.diagnostics.empty?
          return
        end

        error_files = result.diagnostics.select(&:error?).map(&:path).uniq.size
        @out.puts("")
        @out.puts("#{result.error_count} error(s) in #{error_files} file(s)")
      end
    end
  end
end
