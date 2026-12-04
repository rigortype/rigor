# frozen_string_literal: true

require "json"

module Rigor
  module LanguageServer
    # Reads LSP base-protocol frames (`Content-Length: N\r\n\r\n` then N bytes of JSON) from an IO and yields each
    # parsed message, as the `language_server-protocol` gem's `Io::Reader` does, without letting a malformed frame end
    # the session (#3521):
    #
    # - A header block with no `Content-Length`, or a body that is not JSON, yields a {Malformed} the loop answers with
    #   `ParseError` (-32700); reading goes on. The header search is not anchored to a line start, so the bytes of a
    #   body sent without a length are skipped as the prefix of the next header block, and the stream resynchronises
    #   at the next `Content-Length`.
    # - End of input inside a header block or a body ends reading as end of input does, after a log line.
    class FrameReader
      # A frame the reader could not turn into a message; the loop answers it with `code` and `id: null`.
      Malformed = Struct.new(:code, :message)

      HEADER_TERMINATOR = "\r\n\r\n"
      CONTENT_LENGTH = /Content-Length:[ \t]*(\d+)/i

      # @param log — receives one line per malformed frame. Defaults to `warn`, the server's STDERR.
      def initialize(io, log: ->(message) { warn "rigor-lsp: #{message}" })
        @io = io
        @io.binmode
        @log = log
      end

      def read
        while (header = @io.gets(HEADER_TERMINATOR))
          return truncated("a header block", header.bytesize) unless header.end_with?(HEADER_TERMINATOR)

          length = header[CONTENT_LENGTH, 1]
          if length.nil?
            yield malformed("a frame header has no Content-Length: #{header.inspect}")
            next
          end

          body = @io.read(length.to_i) || ""
          return truncated("a #{length}-byte body", body.bytesize) if body.bytesize < length.to_i

          yield parse(body)
        end
      end

      def close
        @io.close
      end

      private

      def parse(body)
        JSON.parse(body, symbolize_names: true)
      rescue JSON::ParserError => e
        malformed("a frame body is not JSON: #{e.message}")
      end

      def malformed(reason)
        @log.call(reason)
        Malformed.new(Server::ERROR_PARSE_ERROR, reason)
      end

      def truncated(what, received)
        @log.call("input ended inside #{what} after #{received} bytes")
        nil
      end
    end
  end
end
