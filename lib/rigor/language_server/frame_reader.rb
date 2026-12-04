# frozen_string_literal: true

require "json"

module Rigor
  module LanguageServer
    # Reads LSP base-protocol frames (header lines, a blank line, then `Content-Length` bytes of JSON) from an IO and
    # yields each parsed message, as the `language_server-protocol` gem's `Io::Reader` does, without letting a
    # malformed frame end the session (#3521):
    #
    # - Header lines end in `\r\n`, as the base protocol says, or in a bare `\n`, which is accepted the same way. Each
    #   line is a header only as a whole line, compared without regard to case, so `X-Content-Length` is not one.
    # - A header block with no `Content-Length`, or a body that is not JSON, yields a {Malformed} the loop answers with
    #   `ParseError` (-32700); reading goes on. After a block without `Content-Length` the bytes up to the next header
    #   are a body sent without a length: the first line read after it may carry them as a prefix, so that line counts
    #   from its last `Content-Length:`, and the stream resynchronises there.
    # - The body is read in chunks of at most {CHUNK} bytes, so what is allocated follows what arrives, not what the
    #   header claims.
    # - End of input inside a header block or a body ends reading as end of input does, after a log line.
    class FrameReader
      # A frame the reader could not turn into a message; the loop answers it with `code` and `id: null`.
      Malformed = Struct.new(:code, :message)

      CHUNK = 64 * 1024
      CONTENT_LENGTH = /\AContent-Length:[ \t]*(\d+)[ \t]*\z/i
      CONTENT_LENGTH_NAME = /Content-Length:/i

      # @param log — receives one line per malformed frame. Defaults to `warn`, the server's STDERR.
      def initialize(io, log: ->(message) { warn "rigor-lsp: #{message}" })
        @io = io
        @io.binmode
        @log = log
      end

      def read
        resyncing = false
        loop do
          lines = read_header
          return if lines.nil?

          length = content_length(lines, resyncing)
          resyncing = length.nil?
          if length.nil?
            yield malformed("a frame header has no Content-Length: #{lines.inspect}")
          else
            body = read_body(length)
            return if body.nil?

            yield parse(body)
          end
        end
      end

      def close
        @io.close
      end

      private

      # The header lines up to the blank line that ends them, without their line ends; nil at end of input. Blank lines
      # before the first header line are skipped.
      def read_header
        lines = []
        received = 0
        while (line = @io.gets("\n"))
          received += line.bytesize
          return truncated("a header block", received) unless line.end_with?("\n")

          line = line.chomp
          next if line.empty? && lines.empty?
          return lines if line.empty?

          lines << line
        end
        truncated("a header block", received) unless received.zero?
      end

      # The last `Content-Length` among `lines`, or nil. While resynchronising, the first line counts from its last
      # `Content-Length:`, past the skipped body's bytes.
      def content_length(lines, resyncing)
        lines = lines.dup
        if resyncing && (start = lines.first.rindex(CONTENT_LENGTH_NAME))
          lines[0] = lines.first[start..]
        end
        lines.filter_map { |line| line[CONTENT_LENGTH, 1] }.last&.to_i
      end

      # `length` bytes, read a chunk at a time; nil, after a log line, when input ends first.
      def read_body(length)
        body = String.new(encoding: Encoding::BINARY)
        while body.bytesize < length
          chunk = @io.read([length - body.bytesize, CHUNK].min)
          return truncated("a #{length}-byte body", body.bytesize) if chunk.nil?

          body << chunk
        end
        body
      end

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
