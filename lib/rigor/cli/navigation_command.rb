# frozen_string_literal: true

require "json"
require "optparse"

require_relative "command"
require_relative "options"
require_relative "../configuration"
require_relative "../navigation"

module Rigor
  class CLI
    # What the ADR-142 navigation commands share: one TARGET, the `navigation/v0` envelope, the refusal and candidate
    # output and the exit statuses (contract `docs/internal-spec/navigation.md`). A subclass names itself with
    # `command_name`, parses its flags with `option_parser`, asks {Navigation::Project} in `ask` and prints in
    # `render_text` and `document_fields`.
    class NavigationCommand < Command
      SCHEMA = "navigation/v0"
      REVISION = 1
      EXIT_STATUS = { ok: 0, refused: 1, ambiguous: 2 }.freeze

      def run
        options = parse_options
        return CLI::EXIT_USAGE if options.nil?

        target = Navigation::Target.parse(@argv.first)
        return CLI::EXIT_USAGE unless accept_target?(target)

        with_configuration(options.fetch(:config)) do |configuration|
          project = Navigation::Project.new(configuration: configuration)
          answer = ask(project, target, options)
          render(answer, target, options)
          EXIT_STATUS.fetch(answer.status)
        end
      rescue Navigation::Target::Error, Navigation::Project::InputError => e
        usage_error(e.message)
        CLI::EXIT_USAGE
      end

      private

      def accept_target?(_target) = true

      def parse_options
        options = default_options
        option_parser(options).parse!(@argv)
        return usage_error("expected one TARGET, got #{@argv.size}") unless @argv.size == 1

        problem = invalid_option(options)
        problem ? usage_error(problem) : options
      rescue OptionParser::ParseError => e
        usage_error(e.message)
      rescue Rigor::ConfigurationError => e
        @err.puts("rigor: #{e.message}")
        nil
      end

      def invalid_option(_options) = nil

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
          @out.puts(JSON.generate(envelope(answer, target, options)))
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
        when Navigation::Target::Position
          fields.merge("kind" => "position", "path" => target.file, "line" => target.line, "column" => target.column)
        else
          fields.merge("class" => target.class_name, "method" => target.method_name, "scope" => target.side&.to_s)
        end
      end

      # The padding that puts a caret under character `caret` of `source`; tabs are kept, so the caret stands there
      # however wide a tab is shown.
      def caret_padding(source, caret) = source[0, caret].to_s.gsub(/[^\t]/, " ")
    end
  end
end
