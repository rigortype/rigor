# frozen_string_literal: true

require_relative "excerpt"

module Rigor
  module Navigation
    # ADR-142 WD3 — a {References::Ledger::Result} as `rigor references` prints it: groups that cover every row, the
    # rows each group prints within the budget and the page, and the files the scan did not read.
    #
    # Nothing here decides a verdict. Every group carries the count of all its rows, whatever is printed.
    module Listing
      # The most rows printed where `--limit` is not given.
      DEFAULT_LIMIT = 200
      # The rows of a `mention.*` group printed where the answer has other evidence than mentions.
      MENTION_ROWS = 5
      # The verdicts that say a row is not this method: one counted line each, listed on request.
      DECIDED = %i[foreign inert other_name].freeze
      # The row shapes that are calls of the name (a `super` is one that spells no bytes of it).
      CALL_SHAPES = %i[call attr_write call_target compound_write super].freeze

      # `kind` is `"definitions"` or `"calls"` for a `bound` group and nil otherwise; `reason` is set for an
      # `unresolved` group. `total` counts every row of the group, `listed` those the budget and `--verdict` select
      # before the page, and `rows` those the page prints.
      Group = Data.define(:verdict, :kind, :reason, :total, :listed, :rows)
      # One printed row. `line` and `column` (1-based, bytes) are the name's; `source` is the line without its
      # indentation, cut to {Excerpt::WIDTH} characters, and `caret` the name's character in it.
      Entry = Data.define(:path, :line, :column, :shape, :source, :truncated, :caret)
      Counts = Data.define(:bound_definitions, :bound_calls, :unresolved, :foreign, :inert, :other_name, :total)
      # The files that are not rows: unclassified text, unreadable (or non-UTF-8 path) and binary.
      Files = Data.define(:unclassified, :unreadable, :binary)
      # `limit` is nil where nothing cuts the list; `listed` is how many rows the groups select and `printed` how
      # many of them this page holds.
      Page = Data.define(:limit, :offset, :listed, :printed)
      Result = Data.define(:name, :family, :counts, :groups, :files, :page)

      module_function

      # @param ledger — a {References::Ledger::Result}.
      # @param path_of — `path_of.call(rel)` answers the path to print for a corpus path.
      # @param bytes_of — `bytes_of.call(rel)` answers the bytes a corpus file's rows were read from.
      def build(ledger, path_of:, bytes_of:, limit: nil, offset: 0, mentions: false, verdict: nil)
        rows = ledger.rows.sort_by { |row| [row.path, row.range.begin] }
        # A mention is never cut where it is the only evidence: no call or `super` row is bound or unresolved.
        evidence = rows.none? { |row| CALL_SHAPES.include?(row.shape) && %i[bound unresolved].include?(row.verdict) }
        limit ||= DEFAULT_LIMIT unless evidence
        selected = groups(rows).map do |key, found|
          [key, found, chosen(key, found, mentions: mentions || evidence, verdict: verdict)]
        end
        page(ledger, selected, path_of: path_of, bytes_of: bytes_of, limit: limit, offset: offset)
      end

      # `[[verdict, kind, reason], rows]`, in print order: bound definitions, bound calls, the unresolved groups that
      # are not mentions, the mention groups, then the decided verdicts.
      def groups(rows)
        by = rows.group_by(&:verdict)
        definitions, calls = by.fetch(:bound, []).partition { |row| row.shape == :def }
        unresolved = by.fetch(:unresolved, []).group_by(&:reason)
                       .sort_by { |reason, _| [mention?(reason) ? 1 : 0, reason] }
        [[[:bound, "definitions", nil], definitions], [[:bound, "calls", nil], calls],
         *unresolved.map { |reason, found| [[:unresolved, nil, reason], found] },
         *DECIDED.map { |verdict| [[verdict, nil, nil], by.fetch(verdict, [])] }]
      end

      def chosen(key, rows, mentions:, verdict:)
        group_verdict, _kind, reason = key
        return (group_verdict == verdict ? rows : []) if DECIDED.include?(group_verdict)
        return rows.first(MENTION_ROWS) if mention?(reason) && !mentions

        rows
      end

      def mention?(reason) = !reason.nil? && reason.start_with?("mention.")

      def page(ledger, selected, path_of:, bytes_of:, limit:, offset:)
        skip = offset
        room = limit
        printed = 0
        built = selected.map do |key, rows, chosen|
          taken = chosen.drop(skip)
          skip = [skip - chosen.size, 0].max
          taken = taken.first(room) if room
          room -= taken.size if room
          printed += taken.size
          group_of(key, rows, chosen, taken.map { |row| entry(row, path_of, bytes_of) })
        end
        listed = selected.sum { |_key, _rows, chosen| chosen.size }
        Result.new(name: ledger.name.to_s, family: family_of(ledger), counts: counts(ledger.rows), groups: built,
                   files: files(ledger.scan, path_of), page: Page.new(limit: limit, offset: offset, listed: listed,
                                                                      printed: printed))
      end

      def group_of((verdict, kind, reason), rows, chosen, entries)
        Group.new(verdict: verdict, kind: kind, reason: reason, total: rows.size, listed: chosen.size, rows: entries)
      end

      def entry(row, path_of, bytes_of)
        read = Excerpt.at(bytes_of.call(row.path), row.range.begin)
        source = read.source.lstrip
        cut = read.source.length - source.length
        Entry.new(path: path_of.call(row.path), line: read.line, column: read.column, shape: row.shape,
                  source: source, truncated: read.truncated, caret: [read.caret - cut, 0].max)
      end

      def family_of(ledger)
        ledger.family.definers.map do |owner, side|
          Reflection::SymbolId.new(owner: owner, name: ledger.name, side: side).to_s
        end.sort
      end

      def counts(rows)
        definitions, calls = rows.select { |row| row.verdict == :bound }.partition { |row| row.shape == :def }
        tally = rows.map(&:verdict).tally
        Counts.new(bound_definitions: definitions.size, bound_calls: calls.size,
                   unresolved: tally.fetch(:unresolved, 0), foreign: tally.fetch(:foreign, 0),
                   inert: tally.fetch(:inert, 0), other_name: tally.fetch(:other_name, 0), total: rows.size)
      end

      def files(scan, path_of)
        listed = lambda do |paths|
          paths.map { |rel| path_of.call(rel.dup.force_encoding(Encoding::UTF_8).scrub) }.sort
        end
        Files.new(unclassified: listed.call(scan.files_of(:text)), unreadable: listed.call(scan.unreadable),
                  binary: listed.call(scan.binary))
      end

      private_class_method :groups, :chosen, :mention?, :page, :group_of, :entry, :family_of, :counts, :files
    end
  end
end
