# frozen_string_literal: true

require_relative "navigation_command"

module Rigor
  class CLI
    # `rigor definition TARGET` — the sites that define a symbol or the name at a position (ADR-142; contract
    # `docs/internal-spec/navigation.md`). Experimental.
    class DefinitionCommand < NavigationCommand
      USAGE = "Usage: rigor definition [--format=text|json] [--overrides] [--config=PATH] TARGET"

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

      def command_name = "definition"

      def default_options = { format: "text", config: nil, overrides: false }

      def ask(project, target, options) = project.definition(target, overrides: options.fetch(:overrides))

      def render_text(answer, _options)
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

      def request_fields(options) = { "overrides" => options.fetch(:overrides) }

      def answer_fields(answer) = overrides_document(answer.overrides)

      def document_fields(answer, _options) = { "sites" => answer.sites.map { |site| site_document(site) } }

      def overrides_document(limits)
        { "overrides_scope" => limits && "configured_files", "includers_open" => limits&.includers_open,
          "outside_definers_possible" => limits&.outside_definers }
      end

      def site_document(site)
        { "path" => site.path, "line" => site.line, "column" => site.column, "mechanism" => site.mechanism.to_s,
          "source" => site.source, "source_truncated" => site.truncated }
      end
    end
  end
end
