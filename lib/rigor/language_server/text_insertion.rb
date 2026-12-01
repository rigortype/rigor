# frozen_string_literal: true

module Rigor
  module LanguageServer
    # Issue #2728 — turns a file and the text a writer made of it into the one insertion an LSP `TextEdit` carries, for
    # {SignatureAction}. Works on binary strings: offsets are bytes until {.position} converts one to UTF-16.
    module TextInsertion
      module_function

      # `[byte offset, inserted bytes]` when `updated` is `current` with one run of bytes inserted, else nil. Both are
      # binary strings. The insertion is moved back toward the start of its line while the text stays the same: one
      # byte back is the same edit when the byte before it equals the insertion's last byte.
      def insertion(current, updated)
        return nil unless updated.bytesize > current.bytesize

        start = common_prefix(current, updated)
        suffix = common_suffix(current, updated, current.bytesize - start)
        return nil unless start + suffix == current.bytesize

        inserted = updated.byteslice(start, updated.bytesize - current.bytesize)
        while start.positive? && (byte = current.getbyte(start - 1)) != 0x0a && byte == inserted.getbyte(-1)
          start -= 1
          inserted = inserted.byteslice(-1, 1) + inserted.byteslice(0, inserted.bytesize - 1)
        end
        [start, inserted]
      end

      def common_prefix(one, other)
        limit = [one.bytesize, other.bytesize].min
        index = 0
        index += 1 while index < limit && one.getbyte(index) == other.getbyte(index)
        index
      end

      def common_suffix(one, other, limit)
        index = 0
        index += 1 while index < limit && one.getbyte(-1 - index) == other.getbyte(-1 - index)
        index
      end

      def crlf?(bytes)
        first = bytes.index("\n")
        !first.nil? && first.positive? && bytes.getbyte(first - 1) == 0x0d
      end

      # The LSP position of byte `offset` in `bytes`: 0-based line, UTF-16 code units into it.
      def position(bytes, offset)
        before = bytes.byteslice(0, offset)
        line_start = (before.rindex("\n") || -1) + 1
        column = before.byteslice(line_start, offset - line_start).force_encoding(Encoding::UTF_8)
        { line: before.count("\n"), character: column.encode(Encoding::UTF_16LE).bytesize / 2 }
      end
    end
  end
end
