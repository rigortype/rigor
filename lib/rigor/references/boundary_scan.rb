# frozen_string_literal: true

module Rigor
  module References
    # ADR-136 WD1 tier 0 and WD6's byte count: where a file spells a name's stem as a whole identifier.
    #
    # This is the independent count {OccurrenceScan} checks the Prism walk against, so it shares no code with
    # {ShapeWalk}: it loads no parser and reads bytes only. A match is the stem's bytes with no identifier byte on
    # either side. Identifier bytes are `[A-Za-z0-9_]` and every byte of 0x80 or above, which keeps a stem inside a
    # multibyte identifier (`fooé`, or a Shift_JIS trail byte) from matching. The `?`, `!` and `=` suffixes and the
    # `@`, `@@` and `$` sigils are not identifier bytes, so `foo?`, `foo=` and `@foo` each hold a match of `foo`: which
    # name the spelling is, is the walk's question, and a sigiled match is a row of another name.
    module BoundaryScan
      # A method name the ledger can be asked about: an identifier, optionally ending in `?`, `!` or `=`. Operator
      # names (`+`, `[]`, `<=>`) have no identifier stem to search for.
      NAME = /\A[A-Za-z_\x80-\xff][A-Za-z0-9_\x80-\xff]*[?!=]?\z/n

      # The bytes that may continue an identifier.
      IDENTIFIER_BYTE = "A-Za-z0-9_\\x80-\\xff"

      module_function

      # The stem of `name`: the name without its `?`, `!` or `=` suffix, as a binary String. Raises ArgumentError for
      # a name that is not an identifier.
      def stem(name)
        bytes = name.to_s.b
        raise ArgumentError, "not a method identifier: #{name.inspect}" unless NAME.match?(bytes)

        bytes.delete_suffix("?").delete_suffix("!").delete_suffix("=")
      end

      # Every identifier-boundary match of `stem` in `bytes`, as `[start, end]` byte offsets in ascending order.
      def matches(bytes, stem)
        source = bytes.b
        return [] unless source.include?(stem)

        pattern = Regexp.new("(?<![#{IDENTIFIER_BYTE}])#{Regexp.escape(stem)}(?![#{IDENTIFIER_BYTE}])".b,
                             Regexp::NOENCODING)
        found = []
        offset = 0
        while (hit = pattern.match(source, offset))
          start = hit.begin(0)
          found << [start, start + stem.bytesize]
          offset = start + stem.bytesize
        end
        found
      end
    end
  end
end
