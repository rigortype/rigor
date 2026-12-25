# frozen_string_literal: true

require "optparse"

require "did_you_mean"

require_relative "../json_text"
require_relative "../analysis/baseline"
require_relative "options"
require_relative "../analysis/runner"
require_relative "../cache/store"
require_relative "../configuration"
require_relative "command"

module Rigor
  class CLI
    # ADR-22 — `rigor baseline {generate,regenerate,dump,drift, prune}` subcommands, backed by
    # `Rigor::Analysis::Baseline`.
    #
    #   rigor baseline generate              # default: rule-ID rows
    #   rigor baseline generate --match-mode message
    #   rigor baseline generate --force      # overwrite existing
    #   rigor baseline generate --output=PATH
    #   rigor baseline regenerate            # unconditional rewrite
    #   rigor baseline dump
    #   rigor baseline drift
    #   rigor baseline prune
    class BaselineCommand < Command # rubocop:disable Metrics/ClassLength
      EXIT_USAGE = 64
      USAGE = "Usage: rigor baseline <subcommand> [options]"
      DEFAULT_BASELINE_PATH = ".rigor-baseline.yml"
      MAX_UNBASELINEABLE_FILES = 10

      SUBCOMMANDS = %w[generate regenerate dump drift prune].freeze

      def run
        subcommand = @argv.shift
        case subcommand
        when nil, "help", "-h", "--help"
          @out.puts(help)
          0
        when "generate" then run_generate
        when "regenerate" then run_regenerate
        when "dump" then run_dump
        when "drift" then run_drift
        when "prune" then run_prune
        else
          @err.puts("Unknown baseline subcommand: #{subcommand.inspect}")
          nearest = ::DidYouMean::SpellChecker.new(dictionary: SUBCOMMANDS).correct(subcommand.to_s).first
          @err.puts("Did you mean `rigor baseline #{nearest}`?") if nearest
          @err.puts(help)
          EXIT_USAGE
        end
      rescue OptionParser::ParseError => e
        @err.puts(e.message)
        EXIT_USAGE
      end

      # The parser of `subcommand`, built without parsing anything (the catalogue reads it, ADR-126 WD3).
      def option_parser(subcommand, options = {})
        case subcommand
        when "generate", "regenerate" then generate_parser(subcommand, options)
        when "dump" then dump_parser(options)
        when "drift" then drift_parser(options)
        when "prune" then prune_parser(options)
        else raise ArgumentError, "unknown baseline subcommand: #{subcommand.inspect}"
        end
      end

      private

      def generate_parser(subcommand, options)
        OptionParser.new do |opts|
          opts.banner = "Usage: rigor baseline #{subcommand} [options]"
          Options.add_config(opts, options)
          opts.on("--output=PATH", "Write baseline to PATH (default: #{DEFAULT_BASELINE_PATH})") do |v|
            options[:output] = v
          end
          opts.on("--match-mode=MODE", %i[rule message],
                  "Row form: rule (default) or message") do |v|
            options[:match_mode] = v
          end
          # `regenerate` always overwrites — no `--force` to offer.
          if subcommand == "generate"
            opts.on("--force", "Overwrite an existing baseline file") { options[:force] = true }
          end
        end
      end

      def dump_parser(options)
        OptionParser.new do |opts|
          opts.banner = "Usage: rigor baseline dump [options]"
          opts.on("--baseline=PATH", "Path to the baseline file (default: #{DEFAULT_BASELINE_PATH})") do |v|
            options[:baseline] = v
          end
          Options.add_format(opts, options, "Output format: text (default) or json")
          opts.on("--rule=RULE", "Filter rows by exact rule id") { |v| options[:rule] = v }
          opts.on("--file=GLOB", "Filter rows by File.fnmatch? glob") { |v| options[:file] = v }
        end
      end

      def drift_parser(options)
        OptionParser.new do |opts|
          opts.banner = "Usage: rigor baseline drift [options]"
          Options.add_config(opts, options)
          opts.on("--baseline=PATH", "Path to the baseline file (default: #{DEFAULT_BASELINE_PATH})") do |v|
            options[:baseline] = v
          end
          opts.on("--only=STATUS", %i[within over cleared reducible],
                  "Show only buckets with the given status (within|over|cleared|reducible)") do |v|
            options[:only] = v
          end
        end
      end

      def prune_parser(options)
        OptionParser.new do |opts|
          opts.banner = "Usage: rigor baseline prune [options]"
          Options.add_config(opts, options)
          opts.on("--baseline=PATH", "Path to the baseline file (default: #{DEFAULT_BASELINE_PATH})") do |v|
            options[:baseline] = v
          end
          opts.on("--dry-run", "Show what would be dropped without writing the file") { options[:dry_run] = true }
        end
      end

      def run_generate
        options = parse_generate_options
        return positional_paths_error("generate") unless @argv.empty?

        path = options.fetch(:output)

        if File.exist?(path) && !options.fetch(:force)
          @err.puts("rigor: #{path} already exists. Re-run with --force to " \
                    "overwrite, or use `rigor baseline regenerate`.")
          return EXIT_USAGE
        end

        write_baseline(options, verb: "wrote baseline to")
      end

      # ADR-22 slice 5 — `regenerate` is `generate --force`: the end-of-quality-improvement-session refresh after
      # landing baseline-reducing fixes. It rewrites the file unconditionally (no existence guard, no `--force` flag),
      # so `rigor baseline regenerate` reads cleanly as "make the baseline match reality again".
      def run_regenerate
        options = parse_generate_options(subcommand: "regenerate")
        return positional_paths_error("regenerate") unless @argv.empty?

        write_baseline(options, verb: "regenerated baseline")
      end

      # Issues #2466 and #2577 — the baseline covers the configured `paths:`, never the positional arguments: a
      # baseline built over a subset would silently drop the entries of every other file. `drift` and `prune`
      # analyse the configured `paths:` and `dump` prints the whole file, so none of the five reads a path argument.
      # Reject them, as `rigor effects update` does (`effects_snapshot_command.rb:54`), rather than honour them.
      def positional_paths_error(subcommand)
        @err.puts("rigor baseline #{subcommand}: unexpected argument(s) #{@argv.map(&:inspect).join(' ')}; " \
                  "#{positional_paths_hint(subcommand)}")
        EXIT_USAGE
      end

      def positional_paths_hint(subcommand)
        case subcommand
        when "dump"
          "dump reads the baseline file, so pass none: use --file=GLOB to filter rows or --baseline=PATH to pick a file"
        when "drift", "prune"
          "#{subcommand} audits the configured `paths:`, so pass none"
        else
          "the baseline is generated from the configured `paths:`, so pass none"
        end
      end

      def write_baseline(options, verb:)
        with_configuration(options.fetch(:config)) do |configuration|
          record_baseline(configuration, options, verb: verb)
        end
      end

      def record_baseline(configuration, options, verb:)
        path = options.fetch(:output)
        diagnostics = collect_diagnostics(configuration, options)

        baseline = Analysis::Baseline.from_diagnostics(diagnostics, match_mode: options.fetch(:match_mode),
                                                                    project_root: Dir.pwd)
        return EXIT_USAGE unless write_baseline_file(path, baseline.to_yaml)

        covered = baseline.buckets.sum(&:count)
        @err.puts(
          "rigor: #{verb} #{path} " \
          "(#{baseline.size} bucket(s) covering #{covered} diagnostic(s); " \
          "match-mode: #{options.fetch(:match_mode)})"
        )
        report_unbaselineable(Analysis::Baseline.unkeyable(diagnostics))
        if configuration.baseline_path.nil?
          # Name the config file that actually governs this project (`.rigor.dist.yml` when no local override
          # exists), so the hint points at the file the user must edit.
          config_name = options.fetch(:config) || Configuration.discover || ".rigor.yml"
          @err.puts(
            "rigor: note — `#{config_name}` does not declare `baseline:`; " \
            "add `baseline: #{path}` to activate the suppression."
          )
        end
        0
      end

      # Diagnostics the baseline cannot key never enter the file, so the next `rigor check` surfaces them. Say so,
      # with how many, why and where; the exit status stays 0 (the file was written as asked).
      def report_unbaselineable(unkeyable)
        return if unkeyable.empty?

        no_rule, no_path = unkeyable.partition { |d| d.qualified_rule.nil? }
        files = unbaselineable_files(no_rule)
        parts = []
        unless no_rule.empty?
          parts << "#{no_rule.size} diagnostic(s) have no rule (parse, path or internal errors) " \
                   "in #{files.size} file(s)"
        end
        parts << "#{no_path.size} diagnostic(s) have no path" unless no_path.empty?
        listing = files.empty? ? "" : ":"
        @err.puts("rigor: #{parts.join('; ')} and cannot be baselined; " \
                  "fix them, or remove or exclude the files#{listing}")
        files.first(MAX_UNBASELINEABLE_FILES).each { |f| @err.puts("  #{f}") }
        extra = files.size - MAX_UNBASELINEABLE_FILES
        @err.puts("  ... and #{extra} more file(s)") if extra.positive?
      end

      def unbaselineable_files(diagnostics)
        root = Pathname.new(Dir.pwd)
        diagnostics.filter_map(&:path).map { |p| relative_to(root, p) }.uniq.sort
      end

      def relative_to(root, path)
        Pathname.new(path).relative_path_from(root).to_s
      rescue ArgumentError
        path
      end

      def parse_generate_options(subcommand: "generate")
        options = {
          config: nil,
          output: DEFAULT_BASELINE_PATH,
          match_mode: :rule,
          force: false
        }
        generate_parser(subcommand, options).parse!(@argv)
        options
      end

      def collect_diagnostics(configuration, _options)
        cache_store = Cache::Store.new(root: configuration.cache_path)
        # The generating run is the loaded configuration with `baseline:` off (#1777): every other key shapes the
        # diagnostic set `rigor check` reports, so it must shape the recorded one too. The baseline filter itself is
        # applied CLI-side by `check` (`CheckCommand#apply_baseline_filter`), never by the runner; clearing it here is
        # defensive.
        configuration_for_generation = override_configuration_baseline_off(configuration)
        runner = Analysis::Runner.new(
          configuration: configuration_for_generation,
          cache_store: cache_store,
          collect_stats: false
        )
        runner.run(configuration_for_generation.paths).diagnostics
      end

      def override_configuration_baseline_off(configuration)
        configuration.without_baseline
      end

      # ---- dump --------------------------------------------------

      def run_dump
        options = parse_dump_options
        return positional_paths_error("dump") unless @argv.empty?

        baseline = load_baseline_or_exit(options.fetch(:baseline))
        return EXIT_USAGE if baseline == :error

        rows = filter_dump_rows(baseline.buckets, options)
        case options.fetch(:format)
        when "json" then @out.puts(JsonText.pretty(dump_to_json(rows)))
        else dump_text(rows, options)
        end
        0
      end

      def parse_dump_options
        options = { baseline: DEFAULT_BASELINE_PATH, format: "text", rule: nil, file: nil }
        dump_parser(options).parse!(@argv)
        options
      end

      def filter_dump_rows(buckets, options)
        buckets.select do |b|
          next false if options[:rule] && b.rule != options[:rule]
          next false if options[:file] && !File.fnmatch?(options[:file], b.file)

          true
        end
      end

      def dump_text(rows, options)
        if rows.empty?
          @out.puts("(no baseline rows matching the supplied filters)")
          return
        end

        # Group by rule for readability; rules with the most entries first.
        by_rule = rows.group_by(&:rule).sort_by { |_rule, group| -group.size }
        by_rule.each do |rule, group|
          total = group.sum(&:count)
          @out.puts("#{rule}  (#{group.size} bucket(s), #{total} occurrence(s))")
          group.sort_by { |b| [-b.count, b.file] }.each do |bucket|
            label = if bucket.message_regex
                      "  #{bucket.file}: #{bucket.count}  ~/#{bucket.message_regex.source}/"
                    else
                      "  #{bucket.file}: #{bucket.count}"
                    end
            @out.puts(label)
          end
          @out.puts("")
        end
        @out.puts("Total: #{rows.size} bucket(s), #{rows.sum(&:count)} occurrence(s)")
        _ = options # reserved for future flags
      end

      def dump_to_json(rows)
        {
          "version" => Analysis::Baseline::CURRENT_VERSION,
          "ignored" => rows.map do |b|
            row = { "file" => b.file, "rule" => b.rule, "count" => b.count }
            row["message"] = b.message_regex.source if b.message_regex
            row
          end
        }
      end

      # ---- drift --------------------------------------------------

      def run_drift
        options = parse_drift_options
        return positional_paths_error("drift") unless @argv.empty?

        baseline = load_baseline_or_exit(options.fetch(:baseline))
        return EXIT_USAGE if baseline == :error

        with_configuration(options.fetch(:config)) do |configuration|
          print_drift(baseline, configuration, options)
        end
      end

      def print_drift(baseline, configuration, options)
        diagnostics = collect_diagnostics(configuration, options)
        drift_rows = baseline.audit(diagnostics)

        shown = if options.fetch(:only).nil?
                  drift_rows.reject { |r| r.delta.zero? }
                else
                  drift_rows.select { |r| r.status == options.fetch(:only) }
                end

        if shown.empty?
          @out.puts("No drift detected.")
          return 0
        end

        report_drift_rows(shown, baseline_path: options.fetch(:baseline))
        0
      end

      def parse_drift_options
        options = {
          config: nil,
          baseline: DEFAULT_BASELINE_PATH,
          only: nil
        }
        drift_parser(options).parse!(@argv)
        options
      end

      def report_drift_rows(rows, baseline_path:) # rubocop:disable Metrics/AbcSize
        @out.puts("Drift report against #{baseline_path}:")
        @out.puts("")
        groups = rows.group_by(&:status)
        %i[over cleared reducible within].each do |status|
          group = groups[status] || []
          next if group.empty?

          @out.puts(drift_section_header(status, group.size))
          group.sort_by { |r| [r.bucket.file, r.bucket.rule] }.each do |row|
            delta_str = row.delta.positive? ? "+#{row.delta}" : row.delta.to_s
            @out.puts("  #{row.bucket.file}  [#{row.bucket.rule}]  " \
                      "#{row.bucket.count} → #{row.actual_count}  (Δ#{delta_str})")
          end
          @out.puts("")
        end
      end

      def drift_section_header(status, count)
        case status
        when :over then "## Over threshold (#{count}) — bucket exceeded; check the regular diagnostic output."
        when :cleared then "## Cleared (#{count}) — `rigor baseline prune` can drop these."
        when :reducible then "## Reducible (#{count}) — tightening opportunity; run `rigor baseline regenerate`."
        when :within then "## Within threshold (#{count})"
        end
      end

      # ---- prune --------------------------------------------------

      def run_prune
        options = parse_prune_options
        return positional_paths_error("prune") unless @argv.empty?

        baseline = load_baseline_or_exit(options.fetch(:baseline))
        return EXIT_USAGE if baseline == :error

        with_configuration(options.fetch(:config)) do |configuration|
          prune_cleared(baseline, configuration, options)
        end
      end

      def prune_cleared(baseline, configuration, options)
        diagnostics = collect_diagnostics(configuration, options)
        drift_rows = baseline.audit(diagnostics)
        cleared = drift_rows.select { |r| r.status == :cleared }

        if cleared.empty?
          @out.puts("No cleared buckets to prune.")
          return 0
        end

        announce_prune(cleared, options.fetch(:baseline))
        return 0 if options.fetch(:dry_run)

        pruned = baseline.without(cleared.map(&:bucket))
        return EXIT_USAGE unless write_baseline_file(options.fetch(:baseline), pruned.to_yaml)

        @err.puts("rigor: pruned #{cleared.size} bucket(s); baseline now has #{pruned.size} entries.")
        0
      end

      def parse_prune_options
        options = {
          config: nil,
          baseline: DEFAULT_BASELINE_PATH,
          dry_run: false
        }
        prune_parser(options).parse!(@argv)
        options
      end

      def announce_prune(cleared, baseline_path)
        @out.puts("#{cleared.size} bucket(s) to prune from #{baseline_path}:")
        cleared.sort_by { |r| [r.bucket.file, r.bucket.rule] }.each do |row|
          @out.puts("  - #{row.bucket.file}  [#{row.bucket.rule}]  (was: #{row.bucket.count})")
        end
      end

      # ---- shared helpers ----------------------------------------

      # #2576 — an output path that cannot be written is a usage error, the same rule `rigor init
      # --path` follows (#2562): one `rigor baseline: cannot write PATH: REASON` line on stderr and
      # exit 64, with no backtrace and no directory created on the way. The bare Errno backtrace read
      # as an internal crash.
      def write_baseline_file(path, content)
        File.write(path, content)
        true
      rescue SystemCallError => e
        @err.puts("rigor baseline: cannot write #{path}: #{e.message.sub(/ @ .*\z/m, '')}")
        false
      end

      def load_baseline_or_exit(path)
        unless File.exist?(path)
          @err.puts("rigor: baseline file not found: #{path}")
          return :error
        end
        Analysis::Baseline.load(path, project_root: Dir.pwd)
      rescue Analysis::Baseline::LoadError => e
        @err.puts("rigor: baseline load failed: #{e.message}")
        :error
      end

      def help
        <<~HELP
          #{USAGE}

          Subcommands:
            generate    Write a fresh baseline file from a `rigor check` run.
            regenerate  Rewrite the baseline unconditionally (post-fix refresh).
            dump        Print the contents of an existing baseline.
            drift       Compare baseline vs current diagnostics (reduction / regression hints).
            prune       Drop cleared buckets (`actual == 0`) from the baseline.

          Run `rigor baseline <subcommand> --help` for subcommand options.
        HELP
      end
    end
  end
end
