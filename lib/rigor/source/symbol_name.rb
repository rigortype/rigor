# frozen_string_literal: true

module Rigor
  module Source
    # The Symbol a name's text denotes, or `nil` when no Symbol can hold its bytes.
    #
    # `"\xff".to_sym` raises EncodingError, and a String literal may carry any bytes, as may a Symbol literal of a file
    # that is not UTF-8 (`:"\xB1"` under `coding: us-ascii`). Every reader of a literal name goes through here, so
    # such a name reads as `nil` — the answer a computed name already gets — instead of aborting the file's analysis
    # (#1821).
    # `valid_encoding?` is the test, not `ascii_only?`: a name that is valid in its own encoding (a binary or Shift_JIS
    # source) is a real Symbol.
    module SymbolName
      module_function

      def of(text)
        text.to_sym if text&.valid_encoding?
      end

      # The Symbol a Symbol literal denotes, for a reader that must keep its place in a list. Ruby makes `:"a\xB1"` in a
      # `coding: us-ascii` file a binary Symbol.
      def of_literal(node) = of(node.unescaped) || node.unescaped.b.to_sym

      # The text a Symbol or String literal denotes, for a message. A `\u` escape makes it UTF-8 whatever the file's
      # encoding is, and Prism says so in a flag beside `#unescaped`, which keeps the encoding of the file (#4254). Not
      # for a name to compare: the engine reads those by `#unescaped` alone (#4282), and two readings of one literal
      # disagree.
      def text(node)
        text = node.unescaped
        return text if text.encoding == Encoding::UTF_8 || !node.forced_utf8_encoding?

        text.dup.force_encoding(Encoding::UTF_8)
      end
    end
  end
end
