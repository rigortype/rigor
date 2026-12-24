# frozen_string_literal: true

require "optparse"

require_relative "../json_text"
require_relative "command"
require_relative "options"
require_relative "../configuration"
require_relative "../navigation"

module Rigor
  class CLI
    # What the ADR-142 navigation commands share: one argument, the `navigation/v0` envelope, the refusal and
    # candidate output, the paging flags and the exit statuses (contract `docs/internal-spec/navigation.md`). A
    # subclass names itself with `command_name`, parses its flags with `option_parser`, asks {Navigation::Project} in
    # `ask` and prints in `render_text` and `document_fields`. Its argument is a TARGET unless it overrides
    # `argument_name` and `parse_argument`.
    class NavigationCommand < Command
      SCHEMA = "navigation/v0"
      REVISION = 1
      EXIT_STATUS = { ok: 0, refused: 1, ambiguous: 2 }.freeze

      # @param world — a {Navigation::HeldWorld} to answer from and keep the world in; nil builds and discards one, as
      #   every command run from a shell does. Only `rigor mcp` passes one.
      def initialize(argv:, out: $stdout, err: $stderr, world: nil)
        super(argv: argv, out: out, err: err)
        @world = world
      end

      def run
        options = parse_options
        return CLI::EXIT_USAGE if options.nil?

        target = parse_argument(@argv.first)
        return CLI::EXIT_USAGE unless accept_target?(target)

        with_configuration(options.fetch(:config)) do |configuration|
          with_project(configuration) do |project|
            answer = ask(project, target, options)
            render(answer, target, options)
            EXIT_STATUS.fetch(answer.status)
          end
        end
      rescue Navigation::Target::Error, Navigation::Project::InputError => e
        usage_error(e.message)
        CLI::EXIT_USAGE
      end

      private

      def with_project(configuration)
        return yield(Navigation::Project.new(configuration: configuration)) unless @world

        @world.use(configuration) do |held|
          yield(Navigation::Project.new(configuration: configuration, held: held))
        end
      end

      def argument_name = "TARGET"

      def parse_argument(argument) = Navigation::Target.parse(argument)

      def accept_target?(_target) = true

      def parse_options
        options = default_options
        option_parser(options).parse!(@argv)
        return usage_error("expected one #{argument_name}, got #{@argv.size}") unless @argv.size == 1

        problem = invalid_option(options)
        problem ? usage_error(problem) : options
      rescue OptionParser::ParseError => e
        usage_error(e.message)
      rescue Rigor::ConfigurationError => e
        @err.puts("rigor: #{e.message}")
        nil
      end

      def invalid_option(_options) = nil

      def add_paging_flags(opts, options, default_limit)
        opts.on("--limit N", Integer, "Print at most N rows (default: #{default_limit})") do |v|
          options[:limit] = v
        end
        opts.on("--offset N", Integer, "Skip the first N listed rows") { |v| options[:offset] = v }
      end

      def invalid_paging(options)
        return "--limit must be at least 1" if options[:limit] && options[:limit] < 1
        return "--offset must not be negative" if options[:offset].negative?
        return "--limit is too large" if oversized?(options[:limit])

        "--offset is too large" if oversized?(options[:offset])
      end

      # Past a machine integer, which the page cannot slice by.
      def oversized?(count) = !count.nil? && count.bit_length > 62

      # A cut page says which rows it holds and how many there are.
      def render_page(page)
        return if page.printed == page.listed

        first = page.printed.zero? ? "none" : "#{page.offset + 1}-#{page.offset + page.printed}"
        @out.puts("rows printed: #{first} of #{page.listed} (--limit, --offset)")
      end

      def page_document(page) = page.to_h.transform_keys(&:to_s)

      def usage_error(message)
        @err.puts("rigor #{command_name}: #{message}")
        @err.puts(self.class::USAGE)
        nil
      end

      def render(answer, target, options)
        case answer.status
        when :refused then @err.puts("rigor #{command_name}: #{answer.reason}")
        when :ambiguous then @err.puts("rigor #{command_name}: ambiguous symbol; ask again with one of the candidates")
        end

        if options.fetch(:format) == "json"
          @out.puts(JsonText.generate(envelope(answer, target, options)))
        else
          answer.candidates.each { |candidate| @out.puts(candidate) }
          render_text(answer, options)
        end
      end

      # The envelope, in the order the document writes it: `request_fields` are the flags the answer echoes,
      # `answer_fields` what qualifies the status, and `document_fields` the answer itself.
      def envelope(answer, target, options)
        { "schema" => SCHEMA, "revision" => REVISION, "command" => command_name,
          "target" => target_document(target), **request_fields(options), "status" => answer.status.to_s,
          "reason" => answer.reason&.to_s, **answer_fields(answer), "candidates" => answer.candidates,
          **document_fields(answer, options) }
      end

      def request_fields(_options) = {}

      def answer_fields(_answer) = {}

      def target_document(target)
        fields = { "argument" => @argv.first, "kind" => "symbol", "path" => nil, "line" => nil, "column" => nil,
                   "class" => nil, "method" => nil, "scope" => nil }
        case target
        when String then fields.merge("kind" => "query")
        when Navigation::Target::Position
          fields.merge("kind" => "position", "path" => target.file, "line" => target.line, "column" => target.column)
        else
          fields.merge("class" => target.class_name, "method" => target.method_name, "scope" => target.side&.to_s)
        end
      end
    end
  end
end
