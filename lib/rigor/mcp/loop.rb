# frozen_string_literal: true

require "json"

module Rigor
  module MCP
    # Reads newline-delimited JSON-RPC 2.0 messages from `input`, dispatches each to `server`, and writes responses to
    # `output`. Runs until input reaches EOF (the client closes the connection).
    #
    # A failure on one request never ends the loop (#3426, #3435): a response the server raises on is answered
    # `-32603` with that request's id, and a response JSON refuses to encode is replaced by the same `-32603`, or by
    # one with a null id when the request's id is not a valid JSON-RPC id. Every later line is still read and answered.
    class Loop
      PARSE_ERROR = -32_700

      def initialize(input:, output:, server:, err: $stderr)
        @input = input
        @output = output
        @server = server
        @err = err
      end

      def run
        @input.each_line do |raw|
          line = raw.chomp
          next if line.empty?

          begin
            request = JSON.parse(line)
          rescue JSON::ParserError => e
            write_response(error_body(nil, PARSE_ERROR, "Parse error: #{scrubbed(e.message)}"))
            next
          end

          answer(request)
        end
      end

      private

      # A notification (no id) is answered by nothing, even when it fails; only its failure is logged.
      def answer(request)
        id = request.is_a?(Hash) ? request["id"] : nil
        response = handle_request(request, id)
        write_response(response, id) if response
      end

      def handle_request(request, id)
        @server.handle(request)
      rescue StandardError => e
        log(e)
        error_body(id, Server::INTERNAL_ERROR, "Internal error") unless id.nil?
      end

      # Writes one response line. JSON refuses a non-finite number or invalid UTF-8, so a response that does not
      # encode is replaced by a `-32603` for its id, or for a null id when the id is itself not a valid JSON-RPC id.
      def write_response(response, id = nil)
        @output.puts(JSON.generate(response))
        @output.flush
      rescue JSON::GeneratorError => e
        log(e)
        fallback = error_body(Server.valid_id?(id) ? id : nil, Server::INTERNAL_ERROR, "Internal error")
        @output.puts(JSON.generate(fallback))
        @output.flush
      end

      def error_body(id, code, message)
        { "jsonrpc" => "2.0", "id" => id, "error" => { "code" => code, "message" => message } }
      end

      # The parser's message can echo the line's bytes, which need not be valid UTF-8. Scrubbing keeps it encodable
      # without echoing the raw bytes.
      def scrubbed(message)
        message.dup.force_encoding(Encoding::UTF_8).scrub
      end

      # Logs in the shape `Server#tools_call` uses for an internal error: the class, the message, and the first frames.
      def log(error)
        @err.puts("rigor mcp: #{error.class}: #{error.message}")
        @err.puts(error.backtrace.first(5).join("\n")) if error.backtrace
      end
    end
  end
end
