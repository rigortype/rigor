# frozen_string_literal: true

require "optionparser"

require_relative "../json_text"
require_relative "../configuration"
require_relative "../config_audit"
require_relative "../analysis/baseline"
require_relative "../analysis/result"
require_relative "../environment/bundle_sig_discovery"
require_relative "../plugin"
require_relative "../plugin/loader"
require_relative "../plugin/services"
require_relative "../plugin_gap_advisory"
require_relative "../reflection"
require_relative "../scope/surface_write"
require_relative "../type/combinator"
require_relative "check_invocation"
require_relative "command"
require_relative "options"
require_relative "json_document"

module Rigor
  class CLI
    # `rigor doctor` — classify existing project findings into setup-problem vs clean-run with a routed next action
    # (ADR-77 WD1).
    #
    # It is a presentation/aggregation layer over data `rigor check` already
    # produces — no new analysis pass and no new diagnostic rule.  The
    # command runs a scoped analysis to gather stats, audits the configuration, validates plugins, and checks baseline
    # drift, then reports a small fixed set of checks with a hint for each failure.
    class DoctorCommand < Command # rubocop:disable Metrics/ClassLength
      USAGE = "Usage: rigor doctor [options]"

      # Check identifiers — the stable JSON contract (`checks[].id`).
      CHECK_CONFIG = "config_audit"
      CHECK_RBS = "rbs_environment"
      CHECK_PLUGINS = "plugins"
      CHECK_BASELINE = "baseline"
      CHECK_PLUGIN_GAP = "plugin_gap"
      CHECK_GEMFILE = "gemfile_install"
      CHECK_PLUGIN_SKEW = "plugin_skew"
      CHECK_BUNDLE_LAYOUT = "bundle_layout"
      CHECK_SURFACE_WRITES = "unbounded_surface_write"
      CHECK_SURFACE_WRITES_IN_TESTS = "unbounded_surface_write_in_tests"

      # @return CLI exit status.
      def run # rubocop:disable Metrics/AbcSize -- one statement per check
        options = parse_options
        configuration = Configuration.load(options.fetch(:config))
        findings = []

        # 1. Config audit (cheap — no analysis needed).
        findings.concat(audit_config(configuration))

        # 2. Run a scoped analysis to gather stats + diagnostics for the
        #    deeper checks, through the shared check-invocation entry point (#148).
        #    `READ_ONLY_OPTIONS` is no-cache so the probe doesn't churn disk.
        invocation = CheckInvocation.run(
          configuration: configuration,
          options: CheckInvocation::READ_ONLY_OPTIONS
        )
        result = invocation.result

        # 3. RBS environment check.
        findings.concat(check_rbs_environment(result))

        # 4. Plugin load check + 8. installation-skew check share one loaded registry.
        registry = load_plugin_registry(configuration)
        findings.concat(check_plugins(registry))

        # 5. Baseline drift check.
        findings.concat(check_baseline(configuration, result))

        # 6. Gems locked that a bundled plugin models, with that plugin not enabled (ADR-96 WD2).
        findings.concat(check_plugin_gap(configuration))

        # 7. Rigor itself resolved as a project dependency.
        findings.concat(check_gemfile_install)

        # 8. A bundled plugin loaded from a different rigortype installation than the engine (#194 slice 3).
        findings.concat(check_plugin_skew(registry))

        # 9. The project's gems are installed somewhere Rigor cannot see (ADR-25 carry-over).
        findings.concat(check_bundle_layout(configuration))

        # 10. The surface writes no bound reaches, with names no literal fixes (ADR-137 WD6), listed for information.
        findings.concat(check_surface_writes(invocation.runner, configuration))

        report(findings, options.fetch(:format))
        findings.any? { |f| f[:status] == :fail } ? 1 : 0
      rescue OptionParser::InvalidArgument => e
        @err.puts(e.message)
        CLI::EXIT_USAGE
      end

      # The parser this command parses with, built without parsing anything: the catalogue reads the
      # flags and formats from it (ADR-126 WD3). `options` is only written by the switches' blocks.
      def option_parser(options = {})
        OptionParser.new do |opts|
          opts.banner = USAGE
          Options.add_config(opts, options)
          Options.add_format(opts, options, "Output format: text (default) or json")
        end
      end

      private

      def parse_options
        options = { config: nil, format: "text" }
        option_parser(options).parse!(@argv)
        options
      end

      # ------------------------------------------------------------------
      # Individual checks — each returns an Array of finding Hashes. A finding has: :check, :status (:pass/:fail/:warn),
      # :message, :hint
      # ------------------------------------------------------------------

      def audit_config(configuration)
        warnings = ConfigAudit.warnings(configuration, project_root: Dir.pwd)
        return [] if warnings.empty?

        messages = warnings.map(&:message)
        [
          {
            check: CHECK_CONFIG,
            status: :fail,
            message: "Configuration warnings: #{messages.size}",
            hint: "Review and fix the flagged entries in your config file."
          }
        ]
      end

      def check_rbs_environment(result)
        stats = result.stats
        return [] unless stats

        quarantined = quarantined_signature_diagnostics(result)
        dropped = inline_rbs_dropped_diagnostics(result)
        [*rbs_environment_status_finding(stats, quarantined, dropped), *inline_rbs_dropped_finding(dropped)]
      end

      # A healthy PASS is withheld while an inline source is dropped: the WARN below says the environment is not whole,
      # and a PASS beside it would contradict it.
      def rbs_environment_status_finding(stats, quarantined, dropped)
        if stats.rbs_classes_total.zero?
          [empty_rbs_env_finding(stats)]
        elsif quarantined.any?
          [degraded_rbs_env_finding(stats, quarantined)]
        elsif dropped.any?
          []
        else
          [healthy_rbs_env_finding(stats)]
        end
      end

      # Issue #3811 — an inline-RBS source the loader dropped, reported as `rbs.coverage.inline-rbs-dropped`. A WARN,
      # as the quarantine is: the annotations in the named files do not bind, so the run is quieter than it should be.
      # The count is of SOURCES the run names (the diagnostic's `source_count`), not of diagnostics.
      def inline_rbs_dropped_finding(dropped)
        return [] if dropped.empty?

        sources = dropped.sum { |diagnostic| diagnostic.source_count || 1 }
        [
          {
            check: CHECK_RBS,
            status: :warn,
            message: "#{sources} inline-RBS source(s) dropped, so their annotations do not bind",
            hint: "Each dropped source is named by `rbs.coverage.inline-rbs-dropped` in the run. Fix the annotation " \
                  "the reader could not render, or remove the duplicate declaration."
          }
        ]
      end

      def empty_rbs_env_finding(stats)
        {
          check: CHECK_RBS,
          status: :fail,
          message: "RBS environment is empty (#{stats.rbs_classes_total} classes available)",
          hint: "The RBS environment failed to build or loaded no signatures. " \
                "Check `signature_paths:` for duplicate declarations, or run " \
                "`rbs collection install` for gem signatures."
        }
      end

      # The env is non-empty precisely BECAUSE the broken file was quarantined, so the class count alone reads
      # as healthy — this is the case doctor used to pass. Classify the diagnostic the run already produced
      # (ADR-77: route existing evidence) rather than re-probing the sig tree.
      def degraded_rbs_env_finding(stats, quarantined)
        {
          check: CHECK_RBS,
          status: :warn,
          message: "RBS environment degraded — #{quarantined.size} `signature_paths:` file(s) " \
                   "skipped, #{stats.rbs_classes_total} classes available",
          hint: "An unparseable `.rbs` is skipped so the rest of the env survives, which makes the " \
                "run quieter, not cleaner: the types it declares are gone. Run `rbs validate` on your " \
                "`sig/` set and fix the parse error. To make this fail the build, opt into the " \
                "`reject-unparseable-signatures` bleeding-edge feature."
        }
      end

      def healthy_rbs_env_finding(stats)
        {
          check: CHECK_RBS,
          status: :pass,
          message: "RBS environment healthy (#{stats.rbs_classes_total} classes available)",
          hint: nil
        }
      end

      def quarantined_signature_diagnostics(result)
        result.diagnostics.select { |diagnostic| diagnostic.rule == "rbs.coverage.quarantined-signature" }
      end

      def inline_rbs_dropped_diagnostics(result)
        result.diagnostics.select { |diagnostic| diagnostic.rule == "rbs.coverage.inline-rbs-dropped" }
      end

      def load_plugin_registry(configuration)
        services = Plugin::Services.new(
          reflection: Reflection,
          type: Type::Combinator,
          configuration: configuration,
          cache_store: nil
        )
        Plugin::Loader.load(configuration: configuration, services: services)
      end

      def check_plugins(registry)
        errors = registry.load_errors
        return [] if errors.empty?

        [
          {
            check: CHECK_PLUGINS,
            status: :fail,
            message: "Plugin load errors: #{errors.size}",
            hint: "Run `rigor plugins --strict` for the full per-plugin report."
          }
        ]
      end

      # WD5 (#194 slice 3) — a bundled plugin should load from the engine's own `plugins/` tree; slice 2
      # anchors it there. This guards the residual anchoring cannot see: a bundled plugin whose resolved file
      # sits OUTSIDE the engine tree — the fallback-require path, or a genuinely mixed installation where a
      # foreign copy was already loaded. That is the #194 skew, which ran the engine with a load-bearing
      # false-positive gate silently missing. Only plugins the engine bundles are checked; a third-party /
      # project-bundle plugin is not the engine's to vouch for and is never flagged, and a nil resolved path
      # (an injected requirer, an in-process no-op load) carries no provenance and is skipped.
      def check_plugin_skew(registry)
        registry.resolved_gem_paths.filter_map do |gem_name, resolved_path|
          next if resolved_path.nil?
          next unless Plugin::Loader.bundled_plugin_path(gem_name)
          next if inside_engine_tree?(resolved_path)

          plugin_skew_finding(gem_name, resolved_path)
        end
      end

      def plugin_skew_finding(gem_name, resolved_path)
        {
          check: CHECK_PLUGIN_SKEW,
          status: :warn,
          message: "Plugin #{gem_name} loaded from a different rigortype installation than the engine " \
                   "(loaded from #{resolved_path}; engine at #{Plugin::Loader::ENGINE_ROOT})",
          hint: "The engine and its bundled plugins are versioned together, so a copy resolved from another " \
                "installation can run the engine with a mismatched plugin (the cause of wrong diagnostics in " \
                "#194). Ensure a single `rigortype` is on the load path — remove any separately-installed " \
                "`rigortype` gem that shadows this checkout, or reinstall so the engine and its `plugins/` " \
                "tree come from one place."
        }
      end

      # True when `resolved_path` lives inside the engine's own tree. Both sides are resolved through
      # `File.realpath` first so a symlinked gem home / checkout (e.g. macOS `/var` → `/private/var`) does not
      # read as foreign; a vanished file degrades to `File.expand_path` rather than raising.
      def inside_engine_tree?(resolved_path)
        engine = real_or_expanded(Plugin::Loader::ENGINE_ROOT)
        target = real_or_expanded(resolved_path)
        target == engine || target.start_with?("#{engine}#{File::SEPARATOR}")
      end

      def real_or_expanded(path)
        File.realpath(path)
      rescue StandardError
        File.absolute_path(path)
      end

      # ADR-25 carry-over — the plain `bundle install` layout. {Environment::BundleSigDiscovery} detects a
      # bundle root only from paths the PROJECT records: `.bundle/config`'s `BUNDLE_PATH`, an in-tree
      # `vendor/bundle`, or the user-global Bundler config. The default layout records none of those — the
      # gems live in the active Ruby's `GEM_HOME`, which is a property of the project's toolchain, and
      # ADR-27 keeps Rigor from running that toolchain to ask. So detection is not a bounded probe Rigor can
      # add; what it CAN do is stop the state being silent. Without this the user sees gem-shipped `sig/`
      # simply not taking effect, with nothing anywhere naming the reason.
      #
      # Warn, never fail: the layout is the Ruby default and is perfectly correct — only ~3% of gems ship
      # `sig/` at all, so most projects lose nothing by it.
      def check_bundle_layout(configuration)
        return [] unless File.file?(File.join(Dir.pwd, "Gemfile.lock"))
        return [] if resolved_bundle_root(configuration)

        [
          {
            check: CHECK_BUNDLE_LAYOUT,
            status: :warn,
            message: "Gems are installed in the active Ruby's default gem home, which Rigor cannot locate — " \
                     "no gem-shipped `sig/` is being discovered",
            hint: "Rigor reads your project as data and never runs its toolchain, so it can only find a " \
                  "bundle whose location the project records (`.bundle/config`'s `BUNDLE_PATH`, an in-tree " \
                  "`vendor/bundle`, or your global Bundler config). Point it at the install root with " \
                  "`bundler.bundle_path:` in `.rigor.yml`, run `bundle config set --local path vendor/bundle` " \
                  "and reinstall, or supply signatures with `rbs collection install` instead."
          }
        ]
      end

      def resolved_bundle_root(configuration)
        Environment::BundleSigDiscovery.resolve_bundle_path(
          bundle_path: configuration.bundler_bundle_path,
          project_root: Dir.pwd,
          auto_detect: configuration.bundler_auto_detect
        )
      rescue StandardError
        # A doctor check must never be the thing that breaks the command it is diagnosing.
        nil
      end

      def check_baseline(configuration, result)
        path = configuration.baseline_path
        return [] if path.nil? || !File.exist?(path)

        baseline = Analysis::Baseline.load(path, project_root: Dir.pwd)
        return [] if baseline.nil? || baseline.empty?

        drifted = baseline.audit(result.diagnostics).reject { |row| row.status == :within }
        return [] if drifted.empty?

        [
          {
            check: CHECK_BASELINE,
            status: :fail,
            message: "Baseline drift detected (#{baseline_drift_summary(drifted)})",
            hint: "Run `rigor baseline regenerate` to refresh the baseline."
          }
        ]
      rescue Analysis::Baseline::LoadError, Psych::SyntaxError => e
        [
          {
            check: CHECK_BASELINE,
            status: :warn,
            message: "Baseline load failed: #{e.message}",
            hint: "Check the baseline file path in your config."
          }
        ]
      end

      def baseline_drift_summary(drifted)
        counts = drifted.group_by(&:status).transform_values(&:size)
        parts = []
        parts << "#{counts.fetch(:over, 0)} over threshold" if counts.key?(:over)
        parts << "#{counts.fetch(:cleared, 0)} cleared" if counts.key?(:cleared)
        parts << "#{counts.fetch(:reducible, 0)} reducible" if counts.key?(:reducible)
        parts.join(", ")
      end

      # ADR-96 WD2 — the plugin-gap advisory, read off each bundled plugin's `target_gems:` rather than the
      # Rails-only tables it replaces. Per plugin, so a Rails app that enabled only `rigor-activerecord` now
      # hears about the other seven; `:warn`, because declining a plugin is a legitimate choice and must not
      # fail the command forever. The one `:fail` is today's behaviour generalised: the project depends on
      # gems Rigor models and enables none of the plugins that model them, which is genuinely unconfigured.
      # Both branches read the lockfile's `DEPENDENCIES` section, never its resolved graph: a transitive
      # `minitest` or `i18n` rides along in nearly every Rails lock, and failing `doctor` on one would fail a
      # correctly configured project.
      def check_plugin_gap(configuration)
        return [] if Configuration.discover.nil?

        gaps = PluginGapAdvisory.gaps(project_root: Dir.pwd, plugins: configuration.plugins)
        return [] if gaps.empty?

        if PluginGapAdvisory.unconfigured?(project_root: Dir.pwd, plugins: configuration.plugins)
          [unconfigured_plugin_finding(gaps)]
        else
          gaps.map { |gap| plugin_gap_finding(gap) }
        end
      end

      def unconfigured_plugin_finding(gaps)
        {
          check: CHECK_PLUGIN_GAP,
          status: :fail,
          message: "#{gaps.size} bundled plugin(s) model gems this project depends on and none is enabled " \
                   "(#{gaps.map(&:plugin_gem).join(', ')})",
          hint: "Add the plugins for your stack to `.rigor.yml` `plugins:` so framework calls resolve."
        }
      end

      def plugin_gap_finding(gap)
        {
          check: CHECK_PLUGIN_GAP,
          status: :warn,
          message: "#{gap.locked_gems.join(', ')} #{gap.locked_gems.one? ? 'is a dependency' : 'are dependencies'} " \
                   "of this project and #{gap.plugin_gem} models it, but it is not enabled",
          hint: "Add `#{gap.plugin_gem}` to `.rigor.yml` `plugins:`, or decline it with an `enabled: false` entry."
        }
      end

      # Rigor is a tool, not a library (ADR-27): resolving it as one of the project's own dependencies pins the
      # application to Rigor's Ruby and drags Rigor's dependency graph into the app's resolution. The gem carries
      # guardrails against arriving here, but they only fire during install and at boot — a project that already
      # made the mistake never sees them again, so doctor names the state.
      def check_gemfile_install
        lock = File.join(Dir.pwd, "Gemfile.lock")
        return [] unless File.file?(lock)
        return [] unless rubygems_sourced_rigortype?(lock)

        [
          {
            check: CHECK_GEMFILE,
            status: :fail,
            message: "Rigor is resolved as a dependency of this project (`rigortype` under GEM in Gemfile.lock)",
            hint: "Remove `rigortype` from the Gemfile and install Rigor on its own — see " \
                  "https://github.com/rigortype/rigor/blob/master/docs/install.md. To keep the version " \
                  "pinned, use `mise use --pin gem:rigortype`, or an isolated `BUNDLE_GEMFILE` holding only " \
                  "Rigor (the CI chapter's pattern), which leaves your application's resolution untouched."
          }
        ]
      end

      # True only when `rigortype` resolves from a GEM remote — i.e. an ordinary `gem "rigortype"` in the app's
      # Gemfile, the case worth reporting.
      #
      # The source is load-bearing, not decoration: Rigor's own repo, every fork of it, and any project vendoring
      # Rigor for development all carry `rigortype` in Gemfile.lock too — under PATH (`remote: .`, from the
      # `gemspec` directive) or GIT. Matching the name alone would fail this check on Rigor itself. Reading the
      # lock by section also keeps a CHECKSUMS entry and a *dependency* line nested under another gem (six-space
      # indent) from counting as a resolution.
      def rubygems_sourced_rigortype?(path)
        section = nil
        in_specs = false

        File.foreach(path) do |line|
          case line
          when /\A(\S.*?)\s*\z/ then (section = Regexp.last_match(1)) && (in_specs = false)
          when /\A  specs:\s*\z/ then in_specs = true
          when /\A    rigortype \(/ then return true if section == "GEM" && in_specs
          end
        end
        false
      rescue StandardError
        false
      end

      # ADR-137 WD6 (#3774 slice S1) — one informational finding per `Top × Every` surface write: a site that may
      # define, remove or change the visibility of a method no literal names, on a receiver no bound reaches (`def
      # install(t, n) = t.define_method(n) { }`). Nothing acts on such a row yet, so the finding passes and carries no
      # hint; a project with none prints nothing.
      def check_surface_writes(runner, configuration)
        root = "#{File.realpath(Dir.pwd)}/"
        test_roots = configuration.resolved_test_paths.map { |dir| "#{File.expand_path(dir)}/" }
        skipped = 0
        findings = (runner.surface_writes || {}).sort.flat_map do |path, rows|
          unbounded = rows.select { |row| Scope::SurfaceWrite.unbounded?(row) }
          next [] if unbounded.empty?
          next (skipped += unbounded.size) && [] if test_file?(path, test_roots)

          shown = File.exist?(path) ? File.realpath(path).delete_prefix(root) : path
          unbounded.map do |row|
            { check: CHECK_SURFACE_WRITES, status: :pass, hint: nil,
              message: "#{shown}:#{Scope::SurfaceWrite.line(row)} — #{Scope::SurfaceWrite.describe(row)}" }
          end
        end
        findings << surface_writes_skipped(skipped) if skipped.positive?
        findings
      end

      # A spec helper's `include(matcher)` is no module mix-in, and a test file is not the code the listing is about.
      # Only `test_paths:` says what a test file is: a file name does not (`action_view/test_case.rb` ships).
      def test_file?(path, test_roots)
        absolute = File.expand_path(path)
        test_roots.any? { |dir| absolute.start_with?(dir) }
      end

      # The count of what the listing left out, under its own id so that no consumer reads it as a site.
      def surface_writes_skipped(count)
        { check: CHECK_SURFACE_WRITES_IN_TESTS, status: :pass, hint: nil,
          message: "#{count} unbounded surface write site(s) under test_paths: not listed" }
      end

      # ------------------------------------------------------------------
      # Reporting
      # ------------------------------------------------------------------

      def report(findings, format)
        case format
        when "json" then report_json(findings)
        else report_text(findings)
        end
      end

      def report_json(findings)
        payload = {
          "status" => findings.any? { |f| f[:status] == :fail } ? "issues_found" : "clean",
          "checks" => findings.map do |f|
            {
              "id" => f[:check].to_s,
              "status" => f[:status].to_s,
              "message" => f[:message],
              "hint" => f[:hint]
            }
          end
        }
        @out.puts(JsonText.pretty(JsonDocument.stamp(payload)))
      end

      def report_text(findings)
        failures = findings.select { |f| f[:status] == :fail }
        warnings = findings.select { |f| f[:status] == :warn }
        passes = findings.select { |f| f[:status] == :pass }

        if failures.empty? && warnings.empty?
          @out.puts("rigor doctor: all checks passed — no setup problems detected.")
        else
          # Count warnings too: a warn-only run (a degraded RBS env, a malformed baseline) used to headline
          # "0 issue(s) found" above the very finding it was reporting.
          @out.puts("rigor doctor: #{summary_counts(failures, warnings)}")
          failures.each { |f| print_finding(f) }
          warnings.each { |f| print_finding(f) } unless warnings.empty?
        end

        passes.each { |f| print_finding(f) } unless passes.empty?
      end

      def summary_counts(failures, warnings)
        parts = []
        parts << "#{failures.size} issue(s)" unless failures.empty?
        parts << "#{warnings.size} warning(s)" unless warnings.empty?
        "#{parts.join(', ')} found"
      end

      def print_finding(finding)
        label = case finding[:status]
                when :fail then "[FAIL]"
                when :warn then "[WARN]"
                else "[PASS]"
                end
        @out.puts("#{label} #{finding[:check]}: #{finding[:message]}")
        @out.puts("  → #{finding[:hint]}") if finding[:hint]
      end
    end
  end
end
