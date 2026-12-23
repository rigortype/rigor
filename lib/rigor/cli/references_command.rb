# frozen_string_literal: true

require_relative "navigation_command"

module Rigor
  class CLI
    # `rigor references TARGET` — every spelling of a method's name, grouped by verdict (ADR-142 WD3; contract
    # `docs/internal-spec/navigation.md`). Experimental.
    class ReferencesCommand < NavigationCommand
      USAGE = "Usage: rigor references [--format=text|json] [--limit=N] [--offset=N] [--mentions] " \
              "[--verdict=NAME] [--deadline=SECONDS] [--config=PATH] TARGET"

      # What every answer says, whatever it holds (ADR-142 rule 3).
      NOT_SEEN = [
        "names built at run time (send, public_send, define_method with a computed name)",
        "callers outside the corpus (a gem, the framework, a vendored directory, a submodule)",
        "git-ignored files",
        "calls that do not spell the name (Foo.new for initialize, x.(), interpolation, for, &x, pattern matching)"
      ].freeze

      # The parser this command parses with, built without parsing anything: the catalogue reads the flags and
      # formats from it (ADR-126 WD3).
      def option_parser(options = {})
        OptionParser.new do |opts|
          opts.banner = USAGE
          Options.add_format(opts, options, "Output format: text (default) or json")
          add_listing_flags(opts, options)
          add_deadline_flag(opts, options)
          Options.add_config(opts, options)
        end
      end

      private

      def add_listing_flags(opts, options)
        opts.on("--limit N", Integer, "Print at most N rows (default: #{Navigation::Listing::DEFAULT_LIMIT})") do |v|
          options[:limit] = v
        end
        opts.on("--offset N", Integer, "Skip the first N listed rows") { |v| options[:offset] = v }
        opts.on("--mentions", "List every mention row instead of the first #{Navigation::Listing::MENTION_ROWS} " \
                              "of each group") { options[:mentions] = true }
        opts.on("--verdict NAME", Navigation::Listing::DECIDED.map(&:to_s),
                "Also list the rows of a decided verdict: #{Navigation::Listing::DECIDED.join(', ')}") do |v|
          options[:verdict] = v.to_sym
        end
      end

      def add_deadline_flag(opts, options)
        opts.on("--deadline SECONDS", Float, "Stop typing files after SECONDS, as the editor does") do |v|
          options[:deadline] = v
        end
      end

      def command_name = "references"

      def default_options
        { format: "text", config: nil, limit: nil, offset: 0, mentions: false, verdict: nil, deadline: nil }
      end

      def invalid_option(options)
        return "--limit must be at least 1" if options[:limit] && options[:limit] < 1
        return "--offset must not be negative" if options[:offset].negative?
        return "--limit is too large" if oversized?(options[:limit])
        return "--offset is too large" if oversized?(options[:offset])

        invalid_deadline(options[:deadline])
      end

      # Past a machine integer, which the page cannot slice by.
      def oversized?(count) = !count.nil? && count.bit_length > 62

      def invalid_deadline(seconds)
        return if seconds.nil?
        return "--deadline must not be negative" if seconds.negative?

        "--deadline must be a finite number of seconds" unless seconds.finite?
      end

      def accept_target?(target)
        return true unless target.is_a?(Navigation::Target::Named) && target.method_name.nil?

        usage_error("#{@argv.first} names no method: write Foo#bar, Foo.baz or FILE:LINE:COL")
        false
      end

      def ask(project, target, options)
        view = options.slice(:limit, :offset, :mentions, :verdict)
        project.references(target, deadline: options.fetch(:deadline), view: view)
      end

      def render_text(answer, _options)
        listing = answer.listing
        return if listing.nil?

        @out.puts("references to `#{listing.name}` of #{listing.family.join(', ')}")
        @out.puts(summary(listing.counts))
        listing.groups.each { |group| render_group(group, listing.counts) }
        render_files(listing.files)
        render_page(listing.page)
        @out.puts("not seen: #{NOT_SEEN.join('; ')}")
      end

      def summary(counts)
        "#{counts.bound_definitions + counts.bound_calls} bound (definitions: #{counts.bound_definitions}, " \
          "calls: #{counts.bound_calls}), #{counts.unresolved} unresolved, #{counts.foreign} foreign, " \
          "#{counts.inert} inert, #{counts.other_name} other_name: #{counts.total} rows"
      end

      def render_group(group, counts)
        @out.puts(header(group, counts))
        group.rows.chunk(&:path).each do |path, rows|
          @out.puts(path)
          rows.each { |row| @out.puts(row_line(row)) }
        end
      end

      # A count of `bound` rows never stands without the count of unresolved ones (ADR-142 rule 2).
      def header(group, counts)
        case group.verdict
        when :bound then "bound #{group.kind}: #{group.total} (#{counts.unresolved} unresolved)"
        when :unresolved then "unresolved #{group.reason}: #{group.total}#{mention_note(group)}"
        else "#{group.verdict}: #{group.total}#{" (--verdict #{group.verdict} lists them)" if group.listed.zero?}"
        end
      end

      def mention_note(group)
        return "" unless group.listed < group.total

        # The cap, not what this page holds: a page may show fewer of them, or none.
        ", capped at #{group.listed} (--mentions lifts the cap)"
      end

      # One row: where the name is, and its line without the indentation. No caret: the column says it (ADR-142,
      # amendment 2026-12-24).
      def row_line(row) = "  #{row.line}:#{row.column} #{row.source}#{' …' if row.truncated}"

      def render_files(files)
        { "unclassified files" => files.unclassified, "unreadable files" => files.unreadable,
          "binary files skipped" => files.binary }.each do |title, paths|
          next if paths.empty?

          @out.puts("#{title}: #{paths.size}")
          paths.each { |path| @out.puts("  #{path}") }
        end
      end

      def render_page(page)
        return if page.printed == page.listed

        first = page.printed.zero? ? "none" : "#{page.offset + 1}-#{page.offset + page.printed}"
        @out.puts("rows printed: #{first} of #{page.listed} (--limit, --offset)")
      end

      def document_fields(answer, options)
        listing = answer.listing
        { "name" => listing&.name, "family" => listing ? listing.family : [],
          "deadline" => options.fetch(:deadline), "counts" => listing && counts_document(listing.counts),
          "groups" => listing ? listing.groups.map { |group| group_document(group) } : [],
          "files" => files_document(listing&.files), "page" => listing && page_document(listing.page),
          "not_seen" => NOT_SEEN }
      end

      def counts_document(counts) = counts.to_h.transform_keys(&:to_s)

      def files_document(files)
        { "unclassified" => files&.unclassified || [], "unreadable" => files&.unreadable || [],
          "binary" => files&.binary || [] }
      end

      def page_document(page) = page.to_h.transform_keys(&:to_s)

      def group_document(group)
        { "verdict" => group.verdict.to_s, "kind" => group.kind, "reason" => group.reason, "total" => group.total,
          "rows" => group.rows.map { |row| row_document(row) } }
      end

      def row_document(row)
        { "path" => row.path, "line" => row.line, "column" => row.column, "shape" => row.shape.to_s,
          "source" => row.source, "source_truncated" => row.truncated }
      end
    end
  end
end
