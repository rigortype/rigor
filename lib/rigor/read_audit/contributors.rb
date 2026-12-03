# frozen_string_literal: true

require_relative "fold_world"

module Rigor
  module ReadAudit
    # Which files contribute to each entry of the fold world: `F` contributes to a row when the fold of `F` alone
    # holds the row's entry, or when folding the project without `F` moves it. The second half is the definition
    # the first only approximates: the fold's finalize pass derives an extender's singleton entries from the
    # extended module's defs and re-anchors one file's compact headers from another file's declarations, so a file
    # moves entries under keys it never names (ADR-134 WD3, "the diff is the definition"). The first half is kept
    # because a leave-one-out fold misses a contributor whose removal another file's equal contribution hides.
    #
    # The leave-one-out half costs one fold per file, so a caller may turn it off; the audit then under-reports the
    # reads no edge covers, never over-reports them.
    class Contributors
      NONE = Set.new.freeze
      ALL = Scope::DiscoveryView::ALL
      EMPTY = Scope::DiscoveryView::EMPTY
      private_constant :NONE, :ALL, :EMPTY

      # The contributors of the project `paths` name, from one walk of each file.
      def self.build(paths, leave_one_out: true)
        bundles = FoldWorld.bundles(paths)
        from_bundles(bundles, paths.select { |path| bundles.key?(path) }, leave_one_out: leave_one_out)
      end

      # The contributors of the project whose seed bundles a run folded, in the order it folded them: what the
      # census uses, since a run's discovery may span more files than the ones it analysed.
      def self.from_bundles(bundles, order = bundles.keys, leave_one_out: true)
        world = FoldWorld.from_bundles(bundles, order)
        contributors = new(order.size)
        order.each do |path|
          contributors.add(FoldWorld.moved(FoldWorld.from_bundles(bundles, [path]), {}), path)
          next unless leave_one_out

          contributors.add(FoldWorld.moved(world, FoldWorld.from_bundles(bundles, order - [path])), path)
        end
        contributors
      end

      # How many files were folded.
      attr_reader :files

      def initialize(files = 0)
        @files = files
        @index = {}
        @by_key = {}
        @by_member = {}
      end

      def add(rows, path)
        rows.each do |member, key, inner|
          (((@index[member] ||= {})[key] ||= {})[inner] ||= Set.new) << path
          ((@by_key[member] ||= {})[key] ||= Set.new) << path
          (@by_member[member] ||= Set.new) << path
        end
      end

      # The files that contribute to the row. A row with no inner key, and a bucket's enumeration, name every entry
      # under their key; a whole-table read and the emptiness row name every entry of the member.
      def of(member, key, inner)
        return @by_member[member] || NONE if key.equal?(ALL) || key.equal?(EMPTY)
        return @by_key.dig(member, key) || NONE if inner.nil? || inner.equal?(ALL)

        @index.dig(member, key, inner) || NONE
      end
    end
  end
end
