# frozen_string_literal: true

require "digest"

require_relative "boundary_scan"
require_relative "corpus"
require_relative "shape_walk"

module Rigor
  module References
    # ADR-136 WD1 tiers 0 and 1 for one name: a row for every place a corpus file spells it.
    #
    # Tier 0 reads every corpus file's bytes and keeps those holding an identifier-boundary match of the stem
    # ({BoundaryScan}). Tier 1 walks each such Ruby file once with Prism ({ShapeWalk}) and word-scans the other
    # kinds. The two meet in WD6's byte-coverage invariant: every match lies in exactly one row. A match no walk claim
    # covers, or that two claims cover, becomes a `mention.unclassified` row rather than vanishing, so a missing
    # classifier arm refuses instead of missing. `super` rows are the one kind that covers no match: they are the
    # calls of the name a `def`'s `super` makes without spelling it.
    #
    # It reads and never writes. Nothing here is stored across calls but the tier-1 memo, keyed by a file's content
    # digest, the name, the target Ruby version and {SCHEMA}.
    class OccurrenceScan
      # Bumped whenever a tier-1 row for the same bytes could change.
      SCHEMA = 1

      # One occurrence (WD1). `range` is a byte range of the name token, sigil and suffix included (for a `super`
      # row, the keyword). `verdict` is nil where tier 2 decides; `targets` stays empty until tier 2 fills it.
      Row = Data.define(:path, :digest, :range, :shape, :verdict, :targets, :reason)

      # The rows for one name, how many identifier-boundary matches tier 0 counted, and the kind of every file that
      # spells the name. Three lists name what the rows do not cover, so a consumer can refuse on them: `unreadable`,
      # the files that could not be read or whose path is not valid UTF-8 (as binary strings); `binary`, the
      # non-Ruby files skipped as binary that hold a match of the stem. Their matches are not in `match_count`.
      Result = Data.define(:name, :rows, :match_count, :files, :unreadable, :binary) do
        # The rows that cover a match: every row but the `super` rows.
        def spelled_rows = rows.reject { |row| row.shape == :super }

        # Paths of files of `kind` that spell the name.
        def files_of(kind) = files.select { |_path, file_kind| file_kind == kind }.keys
      end

      # Word-scanned kinds: the row shape, verdict and reason a match in one gets.
      WORD_ROWS = Ractor.make_shareable(
        {
          rbs: [:rbs_word, nil, nil],
          template: [:template_word, :unresolved, "mention.template"],
          rigor_config: [:text_word, :unresolved, "mention.rigor-config"],
          text: [:text_word, :unresolved, "mention.unclassified-file"]
        }
      )

      # How far before a match a claim covering it can start: a name token's sigil (`@@`) or a whole literal no
      # longer than the stem plus a suffix. Claims starting further back cannot cover the match.
      MAX_TOKEN_REACH = 2

      # @param source — `source.call(rel)` answers the bytes to read a corpus file as (an open buffer's), or nil for
      #   the file's own; nil reads every file from disk.
      def initialize(root, ruby_version: nil, source: nil)
        @corpus = Corpus.new(root)
        @ruby_version = ruby_version
        @source = source
        @memo = {}
      end

      attr_reader :corpus

      # Yields every Ruby file of the corpus with the bytes {#scan} reads it as. A file that cannot be read is not
      # yielded; {Result#unreadable} names it.
      def each_ruby_file
        paths.each do |rel|
          bytes = read(rel)
          yield rel, bytes if bytes && @corpus.kind(rel, bytes) == :ruby
        end
      end

      def scan(name)
        stem = BoundaryScan.stem(name)
        rows = []
        files = {}
        binary = []
        match_count = 0
        listed = paths
        unreadable = @undecodable.dup
        listed.each do |rel|
          bytes = read(rel)
          next unreadable << rel if bytes.nil?
          next unless bytes.include?(stem)

          matches = BoundaryScan.matches(bytes, stem)
          next if matches.empty?

          kind = @corpus.kind(rel, bytes)
          next binary << rel if kind.nil?

          match_count += matches.size
          files[rel] = kind
          rows.concat(file_rows(rel, bytes, kind, name.to_sym, stem, matches))
        end
        Result.new(name: name.to_sym, rows: rows, match_count: match_count, files: files, unreadable: unreadable,
                   binary: binary)
      end

      # The corpus paths, listed once per scanner.
      def paths
        @paths ||= begin
          listed = @corpus.paths
          @undecodable = @corpus.undecodable
          listed
        end
      end

      private

      def read(rel)
        @source&.call(rel)&.b || File.binread(File.join(@corpus.root, rel))
      rescue SystemCallError
        nil
      end

      def file_rows(rel, bytes, kind, name, stem, matches)
        digest = Digest::SHA256.hexdigest(bytes)
        tuples =
          if kind == :ruby
            @memo[[digest, name, @ruby_version, SCHEMA]] ||= ruby_tuples(bytes, name, stem, matches)
          else
            word_tuples(bytes, kind, matches)
          end
        tuples.map do |range, shape, verdict, reason|
          Row.new(path: rel, digest: digest, range: range, shape: shape, verdict: verdict, targets: [], reason: reason)
        end
      end

      # A match after a sigil is another name, and its row's range starts at the sigil, as a Ruby row's does.
      def word_tuples(bytes, kind, matches)
        shape, verdict, reason = WORD_ROWS.fetch(kind)
        matches.map do |from, to|
          start = [from - 2, 0].max
          sigil = bytes.byteslice(start, from - start).to_s[/(?:@@|@|\$)\z/n]
          if sigil
            [(from - sigil.bytesize)...to, shape, :other_name, nil]
          else
            [from...to, shape, verdict, reason]
          end
        end
      end

      def ruby_tuples(bytes, name, stem, matches)
        walk = ShapeWalk.new(bytes, name: name, stem: stem, ruby_version: @ruby_version)
        return matches.map { |from, to| [from...to, :unparsed, :unresolved, "mention.unparsed"] } if walk.unparsed?

        claims = walk.claims.sort_by { |claim| claim.range.begin }
        spelled = matches.map do |from, to|
          covering = covering(claims, from, to)
          next [from...to, :unclassified, :unresolved, "mention.unclassified"] unless covering.size == 1

          claim = covering.first
          [claim.range, claim.shape, claim.verdict, claim.reason]
        end
        spelled + walk.super_claims.map { |claim| [claim.range, claim.shape, claim.verdict, claim.reason] }
      end

      # The claims whose range contains `from...to`. Claims are sorted by start; a token claim is short, so the
      # search starts at the last claim beginning at or before `from` and walks back while one still could cover it.
      def covering(claims, from, to)
        index = claims.bsearch_index { |claim| claim.range.begin > from } || claims.size
        found = []
        (index - 1).downto(0) do |i|
          claim = claims[i]
          break if from - claim.range.begin > MAX_TOKEN_REACH

          found << claim if claim.range.end >= to
        end
        found
      end
    end
  end
end
