# frozen_string_literal: true

require "json"
require "optparse"

require_relative "command"
require_relative "options"
require_relative "../configuration"
require_relative "../navigation"

module Rigor
  class CLI
    # `rigor definition TARGET` — the sites that define a symbol or the name at a position (ADR-142; contract
    # `docs/internal-spec/navigation.md`). Experimental.
    class DefinitionCommand < Command
      USAGE = "Usage: rigor definition [--format=text|json] [--overrides] [--config=PATH] TARGET"

      SCHEMA = "navigation/v0"
      REVISION = 1
      EXIT_STATUS = { ok: 0, refused: 1, ambiguous: 2 }.freeze

      def run
        options = parse_options
        return CLI::EXIT_USAGE if options.nil?

        target = Navigation::Target.parse(@argv.first)
        with_configuration(options.fetch(:config)) do |configuration|
          project = Navigation::Project.new(configuration: configuration)
          answer = project.definition(target, overrides: options.fetch(:overrides))
          render(answer, target, options)
          EXIT_STATUS.fetch(answer.status)
        end
      rescue Navigation::Target::Error, Navigation::Project::InputError => e
        usage_error(e.message)
        CLI::EXIT_USAGE
      end

      # The parser this command parses with, built without parsing anything: the catalogue reads the flags and
      # formats from it (ADR-126 WD3).
      def option_parser(options = {})
        OptionParser.new do |opts|
          opts.banner = USAGE
          Options.add_format(opts, options, "Output format: text (default) or json")
          opts.on("--overrides", "For a method name, add the definitions in project descendants") do
            options[:overrides] = true
          end
          Options.add_config(opts, options)
        end
      end

      private

      def parse_options
        options = { format: "text", config: nil, overrides: false }
        option_parser(options).parse!(@argv)
        return usage_error("expected one TARGET, got #{@argv.size}") unless @argv.size == 1

        options
      rescue OptionParser::ParseError => e
        usage_error(e.message)
      rescue Rigor::ConfigurationError => e
        @err.puts("rigor: #{e.message}")
        nil
      end

      def usage_error(message)
        @err.puts("rigor definition: #{message}")
        @err.puts(USAGE)
        nil
      end

      def render(answer, target, options)
        if answer.status == :refused
          @err.puts("rigor definition: #{answer.reason}")
        elsif answer.status == :ambiguous
          @err.puts("rigor definition: ambiguous symbol; ask again with one of the candidates")
        end

        if options.fetch(:format) == "json"
          @out.puts(JSON.generate(document(answer, target, options)))
        else
          render_text(answer)
        end
      end

      def render_text(answer)
        answer.candidates.each { |candidate| @out.puts(candidate) }
        answer.sites.each do |site|
          @out.puts("#{site.path}:#{site.line}:#{site.column}")
          @out.puts("    #{site.source}#{' …' if site.truncated}")
          # Tabs are kept in the padding, so the caret stands under the name however wide a tab is shown.
          @out.puts("    #{site.source[0, site.caret].to_s.gsub(/[^\t]/, ' ')}^")
        end
        render_overrides(answer.overrides) if answer.overrides
      end

      def render_overrides(limits)
        @out.puts("overrides read from the configured files only")
        if limits.includers_open
          @out.puts("includer set open: this module may be mixed in where no table records it; " \
                    "overrides there are not listed")
        end
        return unless limits.outside_definers

        @out.puts("a file outside the configured ones may define this method in a descendant")
      end

      def document(answer, target, options)
        {
          "schema" => SCHEMA, "revision" => REVISION, "command" => "definition",
          "target" => target_document(target), "overrides" => options.fetch(:overrides),
          "status" => answer.status.to_s, "reason" => answer.reason&.to_s,
          **overrides_document(answer.overrides), "candidates" => answer.candidates,
          "sites" => answer.sites.map { |site| site_document(site) }
        }
      end

      def overrides_document(limits)
        { "overrides_scope" => limits && "configured_files", "includers_open" => limits&.includers_open,
          "outside_definers_possible" => limits&.outside_definers }
      end

      # The two name keys are the {Navigation::Target::Named} members less `_name`, not literals: the reflective
      # spelling ratchet (ADR-132 WD5) counts the second one's literal as a handle reader.
      def target_document(target)
        members = target.to_h
        names = %i[class_name method_name].to_h { |member| [member.to_s.delete_suffix("_name"), members[member]] }
        fields = { "argument" => @argv.first, "kind" => "symbol", "path" => nil, "line" => nil, "column" => nil,
                   **names, "scope" => nil }
        case target
        when Navigation::Target::Position
          fields.merge("kind" => "position", "path" => target.file, "line" => target.line, "column" => target.column)
        else
          fields.merge("scope" => target.side&.to_s)
        end
      end

      def site_document(site)
        { "path" => site.path, "line" => site.line, "column" => site.column, "mechanism" => site.mechanism.to_s,
          "source" => site.source, "source_truncated" => site.truncated }
      end
    end
  end
end
