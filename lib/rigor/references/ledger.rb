# frozen_string_literal: true

require "prism"

require_relative "occurrence_scan"
require_relative "mixin_scan"
require_relative "reverse_ancestry"
require_relative "family"
require_relative "file_sites"
require_relative "receiver_classes"
require_relative "lookups"
require_relative "verdict_rules"
require_relative "../scope"
require_relative "../reflection/method_definers"
require_relative "../reflection/definition_sites"
require_relative "../inference/scope_indexer"
require_relative "../inference/definer_resolution"
require_relative "../analysis/check_rules/receiver_predicates"

module Rigor
  module References
    # ADR-136 WD1 tier 2: the typed verdict of every row tiers 0 and 1 left open, for the family of one definer
    # (WD2, {Family}). Tier 1's verdicts stand; a row it left open is decided here or is unresolved with a WD4 reason.
    #
    # - **A `def`** is `bound` when its owner's side is in the family, `foreign` when it is proven outside `H` (a class
    #   not in `H`, or a module whose includer set is closed and holds nothing in `H`), and `definer.unowned`
    #   otherwise; a `def` the fold did not read is `definer.outside-analysis`.
    # - **A call-shaped row** types its receiver ({ReceiverClasses}); RT is each receiver side with its project
    #   descendants, and each side's lookup is a {Lookups::Landing}. See {VerdictRules} for how landings combine and
    #   which downgrades apply.
    # - **A `super` row** looks the name up past its `def`'s owner (`Scope::ResolutionChain#ancestors_start`), on the
    #   owner's chain for a class and on every includer's for a module.
    # - **A signature word** (a `.rbs` file's, an rbs-inline comment's) is `mention.unparsed`: R3 types no signature.
    #
    # Nothing here is stored: a ledger is computed for one request against one fold ({Context}).
    class Ledger
      Row = OccurrenceScan::Row

      # What the ledger reads of the world:
      #
      # - `scope` and `sites` — the fold's seeded scope and its site reader (`Reflection::DefinitionSites`);
      # - `fold_path` — `fold_path.call(rel)` answers the path the fold read a corpus file under, or nil when the
      #   fold did not read it;
      # - `bytes_of` — the bytes the scan read a corpus file as;
      # - `mixins` — the {MixinScan::Found} of every Ruby file of the corpus;
      # - `unsaved` — the corpus files open in the editor with bytes the world does not read (ADR-124 WD2): their
      #   open rows are `world.unsaved`;
      # - `typing_deadline` — seconds after `typing_started_at` (the request's start; the ledger's creation when nil)
      #   past which the ledger types no file but `cursor_rel` (the cursor's file, always typed), or nil for no limit.
      #   A call row of a file left untyped is `world.incomplete` (WD4: a budget stopped). Files are typed in the
      #   order rows are decided, by path.
      # - `untimed` — `untimed.call` answers the seconds since `typing_started_at` that the deadline does not count
      #   (one-time builds), or nil when every second counts.
      Context = Data.define(:scope, :sites, :fold_path, :bytes_of, :ruby_version, :mixins, :unsaved,
                            :typing_deadline, :typing_started_at, :cursor_rel, :untimed) do
        def initialize(typing_deadline: nil, typing_started_at: nil, cursor_rel: nil, untimed: nil, **) = super
      end

      # The ledger of one name: every row with its verdict, the family, and the facts the surface reports.
      Result = Data.define(:name, :family, :rows, :scan) do
        def bound_rows = rows.select { |row| row.verdict == :bound }

        def unresolved_rows = rows.select { |row| row.verdict == :unresolved }

        # Calls on a `Dynamic` or `top` receiver: absent from a references answer, and counted.
        def untyped_receivers = rows.count { |row| row.reason == "site.untyped-receiver" }

        # The corpus files the scan could not classify that spell the name: other text, unreadable and binary.
        def unclassified_files = (scan.files_of(:text) + scan.unreadable + scan.binary).uniq
      end

      CALL_SHAPES = %i[call attr_write call_target compound_write].freeze
      SIGNATURE_SHAPES = %i[rbs_word rbs_comment].freeze

      # What {#cursor} answers: the `seeds` of the definer a row names, or the `reason` it names none.
      Cursor = Data.define(:seeds, :reason)

      # One ledger reads each file's tree and scope index, and the reverse ancestry, once: a {#cursor} read and the
      # {#build} after it share them.
      def initialize(scan:, context:)
        @scan = scan
        @context = context
        @name = scan.name
        @files = {}
        @typing_started = context.typing_started_at || clock
      end

      # The rows of the family of `seeds`, the sides of the definer under the cursor (`[[owner, side], ...]`).
      def build(seeds)
        keys = def_keys
        prepare(seeds, keys)
        rows = @scan.rows.map { |row| row.verdict.nil? ? decide(row, keys) : row }
        Result.new(name: @name, family: @family, rows: rows.freeze, scan: @scan)
      end

      # The definer a `def` row or a call row names: the `def`'s owner and sides, or the sides each lookup from the
      # call's receiver lands on (the receiver's own sides, not their descendants'). Every lookup must land on one
      # project definer, and every definer must lie in the first one's family; anything else names its reason.
      def cursor(row)
        keys = def_keys
        prepare([], keys)
        seeds, reason = row.shape == :def ? def_seeds(row) : call_seeds(row)
        reason ||= "site.split-receiver" if seeds && split?(seeds, keys)
        Cursor.new(seeds: reason ? nil : seeds, reason: reason)
      end

      # ADR-142 — {#cursor} for a definer named by symbol: the method the class `class_name` answers on `side`. A
      # project `def` the lookup reaches seeds its own owner and side, as a cursor on it does. A name no `def`
      # defines seeds what a call on an exact receiver of the class would land on, and refuses where that call would.
      def definer_cursor(class_name, side)
        owner, on = def_definer(class_name, side)
        if owner
          # A top-level `def` is filed under no owner: the cursor on it refuses, and so does its symbol.
          return Cursor.new(seeds: nil, reason: "definer.unowned") if top_level_only?(owner)

          return Cursor.new(seeds: [[owner, on]], reason: nil)
        end

        keys = def_keys
        prepare([], keys)
        seeds, reason = seeds_from(*@rules.definer_landings(class_name, side))
        reason ||= "site.split-receiver" if seeds && split?(seeds, keys)
        Cursor.new(seeds: reason ? nil : seeds, reason: reason)
      end

      # The parse, sites and scope index of a corpus Ruby file, built once per ledger.
      def file(rel)
        @files[rel] ||= begin
          tree = Prism.parse(@context.bytes_of.call(rel), version: @context.ruby_version).value
          [tree, FileSites.new(tree), nil]
        end
      end

      # The scope index of a corpus file: the scope each node of its tree is typed in, under the fold's scope. A `def`
      # that holds no open call-shaped row of the name is skipped, and its nodes answer nil: a verdict reads the row's
      # own call and the local scope that holds it ({ValueSources::Frame}). Nil for a file the typing deadline leaves
      # untyped.
      def index(rel)
        entry = file(rel)
        return entry[2] if entry[2]

        deadline = @context.typing_deadline
        return nil if deadline && rel != @context.cursor_rel && typing_elapsed >= deadline

        entry[2] = Inference::ScopeIndexer.index(
          entry[0], default_scope: @context.scope, skipped_defs: skipped_defs(rel)
        )
      end

      def scope = @context.scope

      def sites = @context.sites

      # Whether the fold read `rel`: only then does discovery say who owns its `def`s.
      def fold_read?(rel) = !@context.fold_path.call(rel).nil?

      # `[owner, sides]` of a `def` ({FileSites::Def}) of `rel`, as discovery filed it. Nil for a `def` filed under no
      # owner, and for every `def` of a file the fold did not read.
      def owner_of(rel, site)
        fold_path = @context.fold_path.call(rel)
        return nil if site.nil? || fold_path.nil?

        location = site.node.location
        key = @context.sites.def_key(fold_path, location.start_offset, location.end_offset)
        key && [key.owner, key.sides]
      end

      private

      def skipped_defs(rel)
        sites = file(rel)[1]
        @open_calls ||= @scan.rows.select { |row| row.verdict.nil? && CALL_SHAPES.include?(row.shape) }
                             .group_by(&:path)
        sites.defs_without(@open_calls.fetch(rel, []).filter_map { |row| sites.calls[row.range.begin] })
      end

      def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def typing_elapsed = clock - @typing_started - (@context.untimed&.call || 0.0)

      def prepare(seeds, keys)
        @ancestry ||= ReverseAncestry.new(@context.scope, @context.mixins)
        @family = Family.of(seeds, name: @name, scope: @context.scope, ancestry: @ancestry,
                                   both_sides: both_sides(keys))
        @lookups = Lookups.new(name: @name, scope: @context.scope, sites: @context.sites, family: @family,
                               ancestry: @ancestry)
        @rules = VerdictRules.new(ledger: self, family: @family, ancestry: @ancestry, lookups: @lookups,
                                  interceptors: interceptors(keys))
      end

      def both_sides(keys)
        keys.values.grep(Reflection::DefinitionSites::DefKey).select { |key| key.sides.size > 1 }.to_set(&:owner)
      end

      def def_seeds(row)
        owner, sides = owner_of(row.path, file(row.path)[1].defs[row.range.begin])
        return [nil, fold_read?(row.path) ? "definer.unowned" : "definer.outside-analysis"] if owner.nil?

        [sides.map { |side| [owner, side] }, nil]
      end

      def call_seeds(row)
        return [nil, "no_target"] unless CALL_SHAPES.include?(row.shape) && row.verdict.nil?

        seeds_from(*@rules.call_landings(row))
      end

      def seeds_from(reason, landings = nil)
        return [nil, reason] if reason

        side, missed = landings.find { |_side, landing| landing.target.nil? || landing.kind == :unsure }
        return [nil, @rules.landing_reason(side, missed)] if missed

        [landings.map { |_side, landing| [landing.target.owner, landing.target.side] }.uniq, nil]
      end

      # `[owner, side]` of the first entry of the class's chain that holds a `def` of the name, or of the implicit
      # tail where the chain holds no definer; nil where the first definer records no `def`.
      def def_definer(class_name, side)
        found = Reflection.method_definers(class_name, @name, kind: side, scope: scope, sites: sites)
        set = found.candidate_set
        entry = set.hits.first
        candidates = entry ? [[entry.owner, entry.side]] : tail_candidates(set, side)
        candidates.find { |owner, on| def_written?(owner, on) }
      end

      def top_level_only?(owner) = owner == "Object" && scope.user_def_for(owner, @name).nil?

      def tail_candidates(set, side)
        return [] unless side == :instance && (set.implicit_tail || set.declined == :absent)

        Reflection.implicit_tail_definers(@name, scope: scope).map { |id| [id.owner, id.side] }
      end

      # An extended module's entry of a singleton chain is its instance side, so the side read is the entry's.
      def def_written?(owner, side) = !sites.method_sites(owner, @name, side).sites.empty?

      # Whether the seeds lie in more than one family: the first seed's family must hold every other.
      def split?(seeds, keys)
        return false if seeds.size < 2

        family = Family.of(seeds.first(1), name: @name, scope: @context.scope, ancestry: @ancestry,
                                           both_sides: both_sides(keys))
        seeds.any? { |owner, side| !family.member?(owner, side) }
      end

      def decide(row, keys)
        return unresolved(row, "world.unsaved") if @context.unsaved.include?(row.path)
        return unresolved(row, "mention.unparsed") if SIGNATURE_SHAPES.include?(row.shape)

        verdict, targets, reason =
          case row.shape
          when :def then def_verdict(row, keys)
          when :super then @rules.super_verdict(row)
          when *CALL_SHAPES then @rules.call_verdict(row)
          else [:unresolved, [], "mention.unclassified"]
          end
        row.with(verdict: verdict, targets: targets.freeze, reason: reason)
      end

      def unresolved(row, reason) = row.with(verdict: :unresolved, reason: reason)

      # The `DefKey` of every `def` row, by row; nil for a `def` the fold read and filed under no owner, and
      # `:outside` for one in a file the fold did not read.
      def def_keys
        @def_keys ||= @scan.rows.select { |row| row.shape == :def && row.verdict.nil? }.to_h do |row|
          [row, def_key(row)]
        end
      end

      def def_key(row)
        site = file(row.path)[1].defs[row.range.begin]
        return nil if site.nil?

        fold_path = @context.fold_path.call(row.path)
        return :outside if fold_path.nil?

        location = site.node.location
        @context.sites.def_key(fold_path, location.start_offset, location.end_offset)
      end

      def def_verdict(row, keys)
        key = keys[row]
        return [:unresolved, [], "definer.outside-analysis"] if key == :outside
        return [:unresolved, [], "definer.unowned"] if key.nil?

        targets = key.sides.map { |side| Reflection::SymbolId.new(owner: key.owner, name: @name, side: side) }
        return [:bound, targets, nil] if key.sides.any? { |side| @family.member?(key.owner, side) }
        return [:foreign, targets, nil] if key.sides.all? { |side| proven_outside?(key.owner, side) }

        [:unresolved, targets, "definer.unowned"]
      end

      # WD3: a class not in `H` whose ancestry the tables place, or a module whose includer set is closed and none of
      # whose descendants is in `H`.
      def proven_outside?(owner, side)
        return false if @family.related?(owner, side) || @ancestry.unplaced?(owner, side)
        # Every class descends from these, without a table edge to say so.
        return false if ReceiverClasses::ROOTS.include?(owner)
        return true unless @ancestry.module?(owner)

        !@ancestry.open?(owner) && @ancestry.descendants(owner, side).none? { |found| @family.related?(*found) }
      end

      # The module sides outside the family that define the name and whose includer set is open: each may be mixed
      # in ahead of any definer, so no lookup is proven to land where the tables say. Read from the tables, and from
      # the `def` rows of files the fold did not read, by their lexical owner.
      def interceptors(keys)
        found = @ancestry.project_names.select do |owner|
          @ancestry.module?(owner) && !@family.member?(owner, :instance) && @ancestry.open?(owner) &&
            instance_definer?(owner)
        end
        found + keys.filter_map { |row, key| unread_interceptor(row) if key == :outside }
      end

      def instance_definer?(owner)
        !@context.scope.user_def_for(owner, @name).nil? || @context.scope.discovered_method?(owner, @name, :instance)
      end

      # A `def` of a file the fold did not read, written in a module body whose header's last segment a mixin call off
      # a constant and off lexical `self` may name. Matched by that segment: wider than any nesting would be.
      def unread_interceptor(row)
        site = file(row.path)[1].defs[row.range.begin]
        return nil unless site&.module && site.side == :instance && site.segment

        site.segment if @ancestry.opened_segment?(site.segment)
      end
    end
  end
end
