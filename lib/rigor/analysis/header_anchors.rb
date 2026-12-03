# frozen_string_literal: true

module Rigor
  module Analysis
    # Issue #3538 (ADR-134 slice F4) — the header anchors the session's cached files were analysed under, and the
    # test that says a later run may no longer serve them.
    #
    # `class Outer::Leaf` written inside `module Wrap` reopens `::Outer::Leaf` unless a `Wrap::Outer` exists, and
    # whether one does is a fact of the whole project. The cross-file fold adjudicates it and publishes one row per
    # header it re-anchored (`Scope::DiscoveryIndex#header_anchors`, `{name by nesting => settled name}`). A file
    # that starts or stops declaring `Wrap::Outer` (or `Outer`) therefore moves every project-table entry keyed
    # under the header's class, and it names none of those keys: no dependency edge runs from a reader of
    # `Outer::Leaf` to that file, and the header's own file is unchanged.
    #
    # So the rows are stored and compared whole. The fold that settles them runs inside a run, so the comparison is
    # made after one, and a move re-analyses the project (a baseline run over the session's restored seed bundles,
    # which answers as such a run does): it re-keys a class in every table at once (its defs,
    # ancestry, visibilities, constants and marks, and the classes nested under it), and each of those tables has
    # its own reader edge. Rows move when a declaration of the namespace a compact header resolves through appears
    # in or vanishes from the project, and when a re-anchored header is itself added or removed.
    #
    # `rows` is nil when the anchors are unknown: a payload written without them, or a runner whose discovery never
    # ran.
    class HeaderAnchors
      # The anchors `runner` folded.
      def self.of(runner)
        new(runner.header_anchors)
      end

      attr_reader :rows

      def initialize(rows)
        @rows = rows
      end

      # Whether `runner`, which served the files in `served` from the cache, folded anchors other than the ones
      # those files were analysed under. True when either side is unknown and something was served: no diff can be
      # made, so nothing served is proven current. (Unknown rows differ from any folded table, so the one case the
      # inequality misses is both sides unknown.)
      def moved?(runner, served)
        return false if served.empty?

        fresh = runner.header_anchors
        fresh.nil? || fresh != @rows
      end
    end
  end
end
