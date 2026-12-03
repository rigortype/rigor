# frozen_string_literal: true

require_relative "../inference/project_seed_tables"

module Rigor
  module ReadAudit
    # The `fold` parts of the world (ADR-134 WD3) as a function of the per-file seed bundles and of nothing else:
    # `{member => table}` over the {Scope::DiscoveryIndex} members the cross-file fold fills. The read audit folds
    # subsets of one bundle set to learn which files contribute to an entry ({Contributors}), and the purity
    # harness (invariant I5b) folds one bundle set twice under a changed environment and requires {moved} to be
    # empty.
    #
    # It is not `World#moved`: it holds no carried, external or identity part, and nothing decides a reuse from it.
    module FoldWorld
      module_function

      PRESENT = Scope::DiscoveryView::PRESENT

      # The seed bundles of `paths`, each from one walk of its file.
      def bundles(paths)
        Inference::ScopeIndexer.discovered_project_index_incremental(paths, seed_bundles: {}).fetch(:bundles)
      end

      # The fold of `bundles` over `paths`, in that order. No file is read.
      def from_bundles(bundles, paths = bundles.keys)
        indexer = Inference::ScopeIndexer
        classes = {}
        accumulator = indexer.new_def_index_accumulator
        paths.each do |path|
          bundle = bundles[path]
          next if bundle.nil?

          classes.merge!(bundle[:classes])
          indexer.fold_file_index(accumulator, indexer.bundle_to_file_index(bundle, path))
        end
        Inference::ProjectSeedTables.from_index(indexer.finalize_project_index(classes, accumulator))
      end

      # The rows at which two worlds differ, as `[member, key, inner]` (`inner` nil for an entry with no nested
      # table, {PRESENT} for a nested table one side lacks). Comparison is exact: a list compares in order, a typed
      # value by equality. A nested Hash compares entry by entry, without its insertion order.
      def moved(left, right)
        (left.keys | right.keys).each_with_object([]) do |member, rows|
          table_rows(left[member], right[member]) { |key, inner| rows << [member, key, inner] }
        end
      end

      def table_rows(left, right, &)
        return if left == right

        if left.is_a?(Set) || right.is_a?(Set)
          ((left || Set[]) ^ (right || Set[])).each { |entry| yield entry, nil }
        else
          left ||= {}
          right ||= {}
          (left.keys | right.keys).each { |key| entry_rows(key, left[key], right[key], &) }
        end
      end

      def entry_rows(key, left, right)
        return if left == right
        return yield(key, nil) unless nested?(left) || nested?(right)

        yield key, PRESENT if left.nil? || right.nil?
        inner_keys(left, right).each { |inner| yield key, inner }
      end

      def nested?(value) = value.is_a?(Hash) || value.is_a?(Set)

      def inner_keys(left, right)
        return ((left || Set[]) ^ (right || Set[])).to_a if left.is_a?(Set) || right.is_a?(Set)

        left = {} unless left.is_a?(Hash)
        right = {} unless right.is_a?(Hash)
        (left.keys | right.keys).reject { |inner| left.key?(inner) == right.key?(inner) && left[inner] == right[inner] }
      end
    end
  end
end
