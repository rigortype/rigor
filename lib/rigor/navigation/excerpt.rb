# frozen_string_literal: true

require_relative "../language_server/line_index"

module Rigor
  module Navigation
    # The source line a site is printed with.
    module Excerpt
      # The most characters of a line printed. Some matched lines of real projects are hundreds of kilobytes long.
      WIDTH = 160
      # The characters kept ahead of the name where the line is cut ahead of it.
      LEAD = 40
      private_constant :LEAD

      # `line` and `column` are 1-based, the column counted in bytes.
      Read = Data.define(:line, :column, :source, :truncated, :caret)

      module_function

      # The line of byte `offset` of `bytes`, decoded with the encoding the file declares.
      def at(bytes, offset)
        bytes = bytes.b
        start = offset.zero? ? 0 : (bytes.rindex("\n", offset - 1) || -1) + 1
        stop = bytes.index("\n", offset) || bytes.bytesize
        text = bytes.byteslice(start, stop - start).delete_suffix("\r")
        encoding = LanguageServer::LineIndex.declared_encoding(bytes)
        cut(bytes.byteslice(0, start).count("\n") + 1, offset - start + 1,
            decode(text.byteslice(0, offset - start), encoding).length, decode(text, encoding))
      end

      def decode(text, encoding)
        text.dup.force_encoding(encoding).scrub.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end

      def cut(line, column, caret, text)
        whole = Read.new(line: line, column: column, source: text, truncated: false, caret: caret)
        return whole if text.length <= WIDTH

        from = caret < WIDTH - LEAD ? 0 : caret - LEAD
        Read.new(line: line, column: column, source: text[from, WIDTH], truncated: true, caret: caret - from)
      end

      private_class_method :decode, :cut
    end
  end
end
