# frozen_string_literal: true

require_relative "navigation_command"

module Rigor
  class CLI
    # `rigor symbols QUERY` — the project declarations whose name contains QUERY (ADR-142; contract
    # `docs/internal-spec/navigation.md`). Experimental.
    class SymbolsCommand < NavigationCommand
      USAGE = "Usage: rigor symbols [--format=text|json] [--limit=N] [--offset=N] [--config=PATH] QUERY"

      # What every answer says, whatever it holds (ADR-142 rule 3).
      NOT_SEEN = [
        "names only RBS or a gem declares",
        "names built at run time (define_method or attr_* with a computed name, const_set)",
        "names some other calls make (delegate, attr, autoload, Struct member writers)",
        "files outside paths:, files exclude: drops and files that cannot be read",
        "top-level methods, defs in a def or a refine block, and methods of an object or of a class no project file " \
        "declares",
        "inherited, included or extended methods under the receiving name (a subclass's, or M.x after extend self)",
        "classes and constants written in class << self",
        "constants written by path in a multiple assignment or rescue =>, or through a computed base (klass::X = 1)",
        "names the symbol grammar cannot spell or that are not UTF-8"
      ].freeze

      # A line-less row says why.
      NOTES = {
        member: "no line: made by a call or an alias (attr_*, define_method and the like), not by a def it can place",
        unread: "no line: the declaration could not be read"
      }.freeze

      # The parser this command parses with, built without parsing anything: the catalogue reads the flags and
      # formats from it (ADR-126 WD3).
      def option_parser(options = {})
        OptionParser.new do |opts|
          opts.banner = USAGE
          Options.add_format(opts, options, "Output format: text (default) or json")
          add_paging_flags(opts, options, Navigation::Symbols::DEFAULT_LIMIT)
          Options.add_config(opts, options)
        end
      end

      private

      def command_name = "symbols"

      def argument_name = "QUERY"

      def default_options = { format: "text", config: nil, limit: nil, offset: 0 }

      def invalid_option(options) = invalid_paging(options)

      # The query as written, matched literally. It is not a symbol: `#clos` and `::` are part of the text.
      def parse_argument(argument)
        query = argument.dup.force_encoding(Encoding::UTF_8)
        raise Navigation::Target::Error, "#{argument.inspect} is not valid UTF-8" unless query.valid_encoding?
        raise Navigation::Target::Error, "QUERY must not be empty" if query.empty?

        query
      end

      def ask(project, query, options) = project.symbols(query, page: options.slice(:limit, :offset))

      def render_text(answer, _options)
        result = answer.listing
        @out.puts(headline(result))
        result.rows.each { |row| @out.puts(row_line(row)) }
        render_page(result.page)
        @out.puts("not listed: #{NOT_SEEN.join('; ')}")
      end

      # An empty answer says it is not proof (ADR-142 rule 3).
      def headline(result)
        total = result.page.listed
        return "no declaration matches #{result.query.inspect}: not proof that no such name exists" if total.zero?

        "#{total} declaration#{'s' unless total == 1} matching #{result.query.inspect}"
      end

      def row_line(row)
        place = row.line ? "#{row.path}:#{row.line}" : "#{row.path} (#{note_of(row)})"
        "#{row.kind} #{row.name}  #{place}"
      end

      def note_of(row)
        return if row.line

        NOTES.fetch(row.lineless)
      end

      def document_fields(answer, _options)
        result = answer.listing
        { "symbols" => result.rows.map { |row| row_document(row) }, "page" => page_document(result.page),
          "not_seen" => NOT_SEEN }
      end

      def row_document(row)
        { "kind" => row.kind.to_s, "name" => row.name, "side" => row.side&.to_s, "path" => row.path,
          "line" => row.line, "note" => note_of(row) }
      end
    end
  end
end
