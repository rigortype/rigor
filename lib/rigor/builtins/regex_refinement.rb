# frozen_string_literal: true

require_relative "../type"

module Rigor
  module Builtins
    # Maps a curated table of canonical regex sub-patterns onto the imported refinement
    # carriers Rigor already ships (`decimal-int-string`, `lowercase-string`,
    # `uppercase-string`, `numeric-string`, and `non-empty-string`). See
    # `docs/type-specification/imported-built-in-types.md` for the registry the refinements
    # come from.
    #
    # The consumer is `Inference::Narrowing.analyse_match_write`: given `if /(?<year>\d+)/ =~ str;
    # year; end`, `year` narrows to `decimal-int-string` when the named-capture body matches a row
    # in {RULES}, and stays plain `String` otherwise.
    #
    # Recognised body shapes (each row admits the `+` quantifier and the bounded `{n}` /
    # `{n,m}` forms with `n >= 1`):
    #
    #   - `\d`, `[0-9]`            -> decimal-int-string
    #   - `\h`                     -> non-empty-string
    #   - `[0-9a-fA-F]`            -> non-empty-string
    #   - `[0-9a-f]`, `[0-9A-F]`   -> non-empty-string
    #   - `[0-7]`                  -> non-empty-string
    #   - `[a-z]`                  -> lowercase-string
    #   - `[A-Z]`                  -> uppercase-string
    #   - `[[:digit:]]`            -> non-empty-string (#3084: Onigmo's POSIX class also matches
    #     Unicode decimal digits, which `numeric-string`'s predicate rejects)
    #
    # #1004 — the hex/octal digit classes do NOT map to `hex-int-string` / `octal-int-string`.
    # Those refinements' predicates (`Type::Refined` PREDICATES, in `type/refined.rb`) REQUIRE the
    # conventional `0x` / `0o` prefix, but a bare digit class like `[0-9a-fA-F]+` matches "ff" —
    # a string with no prefix at all. Mapping a matched digit run to a refinement its own
    # predicate rejects is unsound (worse than the plain `String` it replaces), so these rows
    # drop to `non-empty-string`: the `+` / `{n}` / `{n,m}` (n >= 1) quantifier already guarantees the
    # captured run is never empty, and that much is true regardless of prefix.
    #
    # Anything outside the table returns `nil` so the calling narrowing site falls back to
    # its previous behaviour (plain `String`). Arbitrary regex semantic equivalence is
    # undecidable, so the table is intentionally a small audited set of canonical shapes
    # rather than a general equivalence checker.
    module RegexRefinement
      # `+` (one-or-more) or `{n}` / `{n,m}` (n >= 1, m >= n). The bound check is enforced
      # separately by {valid_bounds?} after the structural match succeeds, so forms like
      # `\d{0,5}` or `\d{5,3}` reject even though they parse syntactically.
      QUANTIFIER_SOURCE = '(?:\+|\{\d+(?:,\d+)?\})'
      private_constant :QUANTIFIER_SOURCE

      # ADR-15 Phase 4b.x — `Ractor.make_shareable` (not `.freeze`) because the outer Array
      # contains two-element `[Regexp, Symbol]` rows whose inner Arrays are not frozen by the
      # outer freeze. A worker Ractor iterating `RULES.find { ... }` would trip
      # `Ractor::IsolationError` on the first row access.
      RULES = Ractor.make_shareable([
                                      [/\A\\d#{QUANTIFIER_SOURCE}\z/, :decimal_int_string],
                                      [/\A\[0-9\]#{QUANTIFIER_SOURCE}\z/, :decimal_int_string],
                                      [/\A\\h#{QUANTIFIER_SOURCE}\z/, :non_empty_string],
                                      [/\A\[0-9a-fA-F\]#{QUANTIFIER_SOURCE}\z/, :non_empty_string],
                                      [/\A\[0-9a-f\]#{QUANTIFIER_SOURCE}\z/, :non_empty_string],
                                      [/\A\[0-9A-F\]#{QUANTIFIER_SOURCE}\z/, :non_empty_string],
                                      [/\A\[0-7\]#{QUANTIFIER_SOURCE}\z/, :non_empty_string],
                                      [/\A\[a-z\]#{QUANTIFIER_SOURCE}\z/, :lowercase_string],
                                      [/\A\[A-Z\]#{QUANTIFIER_SOURCE}\z/, :uppercase_string],
                                      [/\A\[\[:digit:\]\]#{QUANTIFIER_SOURCE}\z/, :non_empty_string]
                                    ])
      private_constant :RULES

      BOUND_RE = /\{(\d+)(?:,(\d+))?\}\z/
      private_constant :BOUND_RE

      module_function

      # Whether the pattern behind a `source` string narrows at all: casefold and extended mode
      # change what a curated shape matches (casefold widens letter classes past their refinement;
      # extended mode unquotes whitespace), so a pattern compiled with either falls back to the
      # un-narrowed type. Multiline and the encoding flags (`/m`, `/n`, `/e`, `/s`, `/u`) move line
      # anchors or the string encoding only, which no curated row reads, so they keep narrowing.
      # `options` carries the `Regexp#options` bits (which also hold `FIXEDENCODING`/`NOENCODING`;
      # only `IGNORECASE` and `EXTENDED` bail here). Inline directives (`(?i)`, `(?i:...)`) set no
      # options bit, so the source is scanned for an enabled `i` or `x` too, after removing
      # escapes and character classes (a literal `(?i)` in `[(?i)]` or `\\(?i)` is not a flag).
      # The scan reads only the flag letters between `(?` and the closing `:`/`)`, so an `i` or
      # `x` inside a group name (`(?<digits>...)`) never matches; a disable-only `(?-i)` still
      # bails, conservatively.
      CASEFOLD_OR_EXTENDED = Regexp::IGNORECASE | Regexp::EXTENDED
      private_constant :CASEFOLD_OR_EXTENDED

      def ignored_flags?(options, source)
        return true if options.anybits?(CASEFOLD_OR_EXTENDED)

        stripped = source.gsub(/\\./, "").gsub(/\[(?:\\.|[^\]\\])*\]/, "")
        stripped.match?(/\(\?[a-zA-Z-]*[ix][a-zA-Z-]*[):]/)
      end

      # @param body — a regex sub-pattern, typically the inner body of a
      #   `(?<name>body)` named capture. Anchors (`\A`, `\z`, `^`, `$`) are not stripped — the
      #   recogniser table targets bodies that the regex engine treats as anchored to the
      #   capture group bounds.
      # @return the matching imported refinement carrier, or `nil` if
      #   `body` is not a recognised shape.
      def for_capture_body(body)
        return nil if body.nil? || body.empty?

        rule = RULES.find { |pattern, _| pattern.match?(body) }
        return nil if rule.nil?
        return nil unless valid_bounds?(body)

        Type::Combinator.public_send(rule.last)
      end

      # Whole-receiver regime (#164). Where {for_capture_body} narrows a named-capture body —
      # sound *without* anchors because the capture boundary is itself the anchor — this maps a
      # WHOLE regex `source` (as from `Regexp#source` or a literal `RegularExpressionNode`)
      # matched against an entire string via `String#match?` / `=~`. The predicate proves a
      # property of the whole string only when the pattern is fully anchored, so a required
      # leading `\A` **and** trailing `\z` are load-bearing: both must be present, and the inner
      # body must be one of the curated single-char-class shapes {for_capture_body} already
      # audits.
      #
      # Deliberately rejected (each admits a string the carrier would misdescribe):
      #
      #   - bare / one-sided anchoring (`\d+`, `\A\d+`, `\d+\z`) — matches a substring, not the
      #     whole string;
      #   - `\Z` (capital) — anchors before an optional trailing newline, so `"12\n"` matches
      #     `/\A\d+\Z/` yet is not a decimal-int-string;
      #   - line anchors `^` / `$` — match per-line, so `"12\nabc"` matches `/^\d+$/`;
      #   - any inner body outside the curated table (`\w+`, alternation, multi-class).
      #
      # Extended (`//x`) mode is the caller's concern — the char-class table cannot see the
      # free-whitespace/`#`-comment flag from the `source` alone, so consumers bail on it before
      # calling here.
      #
      # @param source — the full regex source string.
      # @return the matching imported refinement carrier, or `nil`.
      def for_whole_pattern(source)
        return nil if source.nil?
        return nil unless source.start_with?('\A') && source.end_with?('\z')

        inner = source[2...-2]
        return nil if inner.nil? || inner.empty?

        for_capture_body(inner)
      end

      # Filters the bounded-quantifier forms to ones whose lower bound is at least 1 and
      # whose upper bound (if any) is at least the lower bound. Without this, `\d{0,5}` would
      # be accepted even though it admits the empty string, which is not a valid
      # `decimal-int-string`.
      def valid_bounds?(body)
        m = BOUND_RE.match(body)
        return true if m.nil?

        low = Integer(m[1])
        return false if low < 1

        high = m[2] && Integer(m[2])
        return true if high.nil?

        low <= high
      end
    end
  end
end
