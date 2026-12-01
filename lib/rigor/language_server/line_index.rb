# frozen_string_literal: true

require "prism"

module Rigor
  module LanguageServer
    # Issue #2795 — the one conversion between Rigor's positions and the LSP's, for every position the server sends or
    # reads.
    #
    # Rigor, like Prism, counts a column in bytes. The server declares `positionEncoding: "utf-16"`, so a `character`
    # on the wire counts UTF-16 code units. The two agree on an ASCII line only: `あ` is three bytes and one unit, `😀`
    # four bytes and two units. Converting needs the text the position belongs to, so an index is built over one text
    # and every position is converted against it. A diagnostic's position is converted against the bytes the analysis
    # read, never against a newer buffer.
    #
    # Lines end at `\n`, as Prism counts them; a `\r` before it belongs to the terminator, not the line. A column past
    # the end of its line clamps to the line's end. A line the text does not have leaves the column as given, so a
    # caller that reports an out-of-range line keeps doing so.
    #
    # Bytes that are not valid in the index's encoding count one unit each and are never split.
    class LineIndex
      # A UTF-8 character of four bytes is above U+FFFF, which UTF-16 writes as a surrogate pair.
      UTF8_SURROGATE_PAIR_BYTES = 4

      # @param text — the text the positions belong to, in any encoding; read as bytes.
      # @param encoding — the encoding the client decoded the text with. A buffer the client sent is UTF-8 (the
      #   protocol is JSON); a file read from disk is in the encoding its magic comment declares.
      def initialize(text, encoding: Encoding::UTF_8)
        @bytes = text.b
        @encoding = encoding
        @line_starts = [0]
        offset = 0
        while (newline = @bytes.index("\n", offset))
          offset = newline + 1
          @line_starts << offset
        end
      end

      # An index over a file as the engine reads it from disk: in the encoding its magic comment declares.
      # @return nil when the file cannot be read.
      def self.for_file(path)
        bytes = File.binread(path)
        new(bytes, encoding: declared_encoding(bytes))
      rescue SystemCallError
        nil
      end

      # The encoding a Ruby source declares, as Prism reads it; UTF-8 when it declares none or one Ruby does not know.
      def self.declared_encoding(bytes)
        Prism.parse(bytes).encoding
      rescue StandardError
        Encoding::UTF_8
      end

      def line_count = @line_starts.size

      # The UTF-16 code units in the first `byte_column` bytes of the 0-based `line`. A byte column inside a character
      # rounds down to the character's start.
      def character(line, byte_column)
        return byte_column unless line?(line)

        text = line_text(line)
        limit = byte_column.clamp(0, text.bytesize)
        return limit if text.ascii_only?

        units = 0
        bytes = 0
        text.each_char do |char|
          bytes += char.bytesize
          break if bytes > limit

          units += utf16_units(char)
        end
        units
      end

      # The byte column that `character` UTF-16 code units into the 0-based `line` address. A unit inside a surrogate
      # pair rounds down to the character's start.
      def byte_column(line, character)
        return character unless line?(line)

        text = line_text(line)
        return character.clamp(0, text.bytesize) if text.ascii_only?

        bytes = 0
        remaining = character
        text.each_char do |char|
          units = utf16_units(char)
          break if units > remaining

          remaining -= units
          bytes += char.bytesize
        end
        bytes
      end

      # The byte offset into the text that an LSP position addresses, or nil for a line the text does not have.
      def offset(line, character)
        return nil unless line?(line)

        @line_starts.fetch(line) + byte_column(line, character)
      end

      # The LSP `Position` of byte `offset` into the text.
      def position(offset)
        line = (@line_starts.bsearch_index { |start| start > offset } || @line_starts.size) - 1
        { line: line, character: character(line, offset - @line_starts.fetch(line)) }
      end

      # The LSP `Range` of a Prism `Location` over the text.
      def range(location)
        start_line = location.start_line - 1
        end_line = location.end_line - 1
        {
          start: { line: start_line, character: character(start_line, location.start_column) },
          end: { line: end_line, character: character(end_line, location.end_column) }
        }
      end

      private

      def line?(line) = line.is_a?(Integer) && line.between?(0, @line_starts.size - 1)

      # The byte offset where `line`'s text ends: before its `\n` or `\r\n`, or at the end of the text.
      def line_end(line)
        next_start = @line_starts[line + 1]
        return @bytes.bytesize if next_start.nil?

        stop = next_start - 1
        stop -= 1 if stop > @line_starts.fetch(line) && @bytes.getbyte(stop - 1) == 0x0d
        stop
      end

      def line_text(line)
        start = @line_starts.fetch(line)
        slice(start, line_end(line))
      end

      def slice(from, to) = (@bytes.byteslice(from, to - from) || +"").force_encoding(@encoding)

      def utf16_units(char)
        return 1 unless char.valid_encoding?
        return char.bytesize == UTF8_SURROGATE_PAIR_BYTES ? 2 : 1 if @encoding == Encoding::UTF_8

        char.encode(Encoding::UTF_16LE).bytesize / 2
      rescue EncodingError
        1
      end
    end
  end
end
