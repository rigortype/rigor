# frozen_string_literal: true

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
    # Bytes that are not valid in the index's encoding count one unit per maximal invalid subpart, as `String#scrub`
    # replaces them and as a client decoding them shows them, and are never split.
    class LineIndex
      # A UTF-8 character of four bytes is above U+FFFF, which UTF-16 writes as a surrogate pair.
      UTF8_SURROGATE_PAIR_BYTES = 4

      UTF8_BOM = "\xEF\xBB\xBF".b.freeze

      # A magic comment naming the source encoding (`# encoding: Shift_JIS`, `# -*- coding: euc-jp -*-`,
      # `# vim: fileencoding=...`), as Ruby reads it.
      # Leading blanks before the `#` are allowed, as Prism allows them.
      MAGIC_ENCODING = /\A[ \t]*#.*?coding\s*[:=]\s*([\w.-]+)/in

      # @param text — the text the positions belong to, in any encoding; read as bytes.
      # @param encoding — the encoding the client decoded the text with. A buffer the client sent is UTF-8 (the
      #   protocol is JSON).
      # @param skip_bom — true for a file's bytes read from disk: a client does not show a leading UTF-8 BOM, while
      #   Prism counts its three bytes in line 1's columns. Those bytes then map to unit 0.
      def initialize(text, encoding: Encoding::UTF_8, skip_bom: false)
        @bytes = text.b
        @encoding = encoding
        @bom = skip_bom && @encoding == Encoding::UTF_8 && @bytes.start_with?(UTF8_BOM) ? UTF8_BOM.bytesize : 0
        @line_starts = [0]
        offset = 0
        while (newline = @bytes.index("\n", offset))
          offset = newline + 1
          @line_starts << offset
        end
      end

      # An index over a file as it is on disk, for a client that holds it as `client_text`.
      #
      # A client decodes a file by its own settings, not by the Ruby magic comment (VS Code reads UTF-8 by default).
      # So the declared encoding applies only when the disk bytes decoded in it have the client's lines, each of the
      # same UTF-16 length (`\r` aside: a client normalises line endings, and only lengths affect the conversion);
      # otherwise the bytes are read as UTF-8, as a client that decoded them so shows them.
      # @return nil when the file cannot be read.
      def self.for_file(path, client_text: nil)
        bytes = File.binread(path)
        new(bytes, encoding: client_encoding(bytes, client_text), skip_bom: true)
      rescue SystemCallError
        nil
      end

      def self.client_encoding(bytes, client_text)
        declared = declared_encoding(bytes)
        return Encoding::UTF_8 if declared == Encoding::UTF_8 || client_text.nil?

        decoded = bytes.b.delete_prefix(UTF8_BOM).force_encoding(declared).encode(Encoding::UTF_8)
        client = client_text.b.force_encoding(Encoding::UTF_8).scrub
        utf16_line_lengths(decoded) == utf16_line_lengths(client) ? declared : Encoding::UTF_8
      rescue EncodingError
        Encoding::UTF_8
      end

      # The UTF-16 length of each line of a UTF-8 `text`, without its `\r\n` or `\n`.
      def self.utf16_line_lengths(text)
        text.split("\n", -1).map { |line| line.delete_suffix("\r").encode(Encoding::UTF_16LE).bytesize / 2 }
      end

      # The encoding a Ruby source declares in a magic comment on its first line, or on its second after a shebang;
      # UTF-8 when it declares none or one Ruby does not know. Reads those two lines only.
      def self.declared_encoding(bytes)
        first, second = bytes.b.each_line.first(2)
        candidates = first&.start_with?("#!") ? [first, second] : [first]
        name = candidates.compact.filter_map { |line| line[MAGIC_ENCODING, 1] }.first
        encoding = name && Encoding.find(name)
        return Encoding::UTF_8 if encoding.nil? || encoding.dummy?

        # Ruby's Shift_JIS maps 0x8160 to U+301C and has no `①`; clients decode Shift_JIS as cp932 (Windows-31J).
        encoding == Encoding::Shift_JIS ? Encoding::Windows_31J : encoding
      rescue ArgumentError
        Encoding::UTF_8
      end

      def line_count = @line_starts.size

      # The UTF-16 code units in the first `byte_column` bytes of the 0-based `line`. A byte column inside a character
      # rounds down to the character's start.
      def character(line, byte_column)
        return byte_column unless line?(line)

        text = line_text(line)
        limit = (byte_column - lead(line)).clamp(0, text.bytesize)
        return limit if text.ascii_only?

        units = 0
        bytes = 0
        each_segment(text) do |size, width|
          bytes += size
          break if bytes > limit

          units += width
        end
        units
      end

      # The byte column that `character` UTF-16 code units into the 0-based `line` address. A unit inside a surrogate
      # pair rounds down to the character's start.
      def byte_column(line, character)
        return character unless line?(line)

        text = line_text(line)
        return lead(line) + character.clamp(0, text.bytesize) if text.ascii_only?

        bytes = 0
        remaining = character
        each_segment(text) do |size, width|
          break if width > remaining

          remaining -= width
          bytes += size
        end
        lead(line) + bytes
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

      # The bytes at the start of `line` that no client shows: a skipped BOM, on the first line only.
      def lead(line) = line.zero? ? @bom : 0

      # The byte offset where `line`'s text ends: before its `\n` or `\r\n`, or at the end of the text.
      def line_end(line)
        next_start = @line_starts[line + 1]
        return @bytes.bytesize if next_start.nil?

        stop = next_start - 1
        stop -= 1 if stop > line_start(line) && @bytes.getbyte(stop - 1) == 0x0d
        stop
      end

      def line_start(line) = @line_starts.fetch(line) + lead(line)

      def line_text(line)
        start = line_start(line)
        (@bytes.byteslice(start, line_end(line) - start) || +"").force_encoding(@encoding)
      end

      # Yields `[bytes, UTF-16 units]` for each character of `text`, and for each maximal invalid subpart (one unit).
      # `each_char` splits an invalid sequence into single bytes; `scrub` tells how long each subpart is.
      def each_segment(text)
        return text.each_char { |char| yield char.bytesize, utf16_units(char) } if text.valid_encoding?

        subparts = []
        text.scrub do |bad|
          subparts << bad.bytesize
          ""
        end
        skip = 0
        text.each_char do |char|
          if char.valid_encoding?
            yield char.bytesize, utf16_units(char)
          elsif skip.positive?
            skip -= 1
          else
            size = subparts.shift || 1
            skip = size - 1
            yield size, 1
          end
        end
      end

      def utf16_units(char)
        return char.bytesize == UTF8_SURROGATE_PAIR_BYTES ? 2 : 1 if @encoding == Encoding::UTF_8

        char.encode(Encoding::UTF_16LE).bytesize / 2
      rescue EncodingError
        1
      end
    end
  end
end
