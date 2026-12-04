# frozen_string_literal: true

require_relative "../reflection/method_definers"

module Rigor
  module References
    # ADR-136 WD3 — where a lookup of the name from one class side lands, read from `Reflection.method_definers`
    # (ADR-119, amendment 2026-12-02) and never from the candidate set's own verdict: `closed?` is the condition a
    # typed verdict needs, and `Known` alone is evidence, not proof.
    #
    # A {Landing} is `:in` (one definer, in the family), `:out` (one definer outside it, a project `def` or an RBS
    # declaration), `:absent` (no definer: `NoMethodError` or `method_missing`) or `:unsure` with the reason the set
    # does not stand. Every set that is not closed is `:unsure`, so a tainted chain never reads as resolved.
    class Lookups
      Landing = Data.define(:kind, :target, :reason)

      # Taints that say the chain's surface is open (WD4 `surface.open`: a removal, a rewritten surface, an unnamed
      # mixin); every other taint says the hierarchy is incomplete (a hook that mixes in, an object extension).
      OPEN_SURFACE_TAINTS = %i[removal dynamic_surface set_unknown_mark].freeze

      # The declines after which the set has no hit for a reason the absent logic reads: no definer at all, or only
      # external entries, or the implicit `Object`.
      ABSENT_DECLINES = [:absent, :external, :implicit_object, nil].freeze

      def initialize(name:, scope:, sites:, family:)
        @name = name.to_sym
        @scope = scope
        @sites = sites
        @family = family
        @memo = {}
        @forwarding = {}
      end

      def landing(owner, side) = (@memo[[owner, side]] ||= compute(owner, side))

      # Whether a lookup that finds no definer on `[owner, side]` may still be answered: a project `method_missing`,
      # or an RBS one no `BasicObject` default stands for (`Delegator`'s).
      def forwarding?(owner, side)
        @forwarding.fetch([owner, side]) { @forwarding[[owner, side]] = forwards?(owner, side) }
      end

      # Whether a lookup past `from` on `chain` that the definer read declines on its external entries reaches a
      # `method_missing` and nothing else: no project entry there records the name, RBS knows every external entry and
      # declares the name on none, and one has a `method_missing` that may forward (`SimpleDelegator`, red team A11).
      def forwards_past?(chain, from)
        entries = chain.entries.drop(from)
        externals = entries.select(&:external?)
        return false if externals.empty?
        return false if entries.any? { |entry| !entry.external? && records?(entry.name, entry.side) }

        spellings = externals.map(&:candidates)
        known = spellings.all? { |names| names.any? { |name| rbs_known?(name) } }
        known && forwards_only?(spellings.flatten, chain.side)
      end

      private

      # No external spelling declares the name, and one has a forwarding `method_missing`.
      def forwards_only?(names, side)
        names.none? { |name| rbs_method(name, side, @name) } && names.any? { |name| rbs_forwards?(name, side) }
      end

      def records?(owner, side)
        if side == :singleton
          !@scope.singleton_def_for(owner, @name).nil? || @scope.discovered_method?(owner, @name, :singleton)
        else
          !@scope.user_def_for(owner, @name).nil? || @scope.discovered_method?(owner, @name, :instance)
        end
      end

      def rbs_known?(name) = Reflection.rbs_class_known?(name, scope: @scope)

      def compute(owner, side)
        return external(owner, side) unless project?(owner)

        definers = Reflection.method_definers(owner, @name, kind: side, scope: @scope, sites: @sites)
        if definers.closed? && definers.targets.size == 1
          target = definers.targets.first
          return Landing.new(kind: @family.member?(target.owner, target.side) ? :in : :out, target: target, reason: nil)
        end

        reason = unsure_reason(definers)
        return Landing.new(kind: :unsure, target: nil, reason: reason) if reason

        absent_or_external(definers.candidate_set)
      end

      # The WD4 reason a set that is not closed stands for, or nil when it has no hit and nothing says it may have
      # one (the absent logic decides).
      def unsure_reason(definers)
        set = definers.candidate_set
        return "surface.open" if set.tainted.intersect?(OPEN_SURFACE_TAINTS)
        return "surface.incomplete-hierarchy" if set.incomplete || !set.tainted.empty?
        return "definer.unowned" if definers.unowned_def?
        return "surface.incomplete-hierarchy" unless ABSENT_DECLINES.include?(set.declined)
        return "surface.incomplete-hierarchy" unless set.hits.empty? && set.unnamed.empty? && set.extended.empty?

        nil
      end

      # A set with no hit: the externals all declare the name (it lands on a library's method), or nothing does.
      def absent_or_external(set)
        if set.declined == :external && set.externals.all? { |_entry, standing| standing == :declares }
          return Landing.new(kind: :out, target: nil, reason: nil)
        end
        return Landing.new(kind: :absent, target: nil, reason: nil) if set.declined == :absent && !set.implicit_tail

        Landing.new(kind: :unsure, target: nil, reason: "surface.incomplete-hierarchy")
      end

      # A class no table names: RBS says whether it answers the name. A project module cannot be on its chain
      # without the project reopening it, which would make it a project class.
      def external(owner, side)
        return Landing.new(kind: :out, target: nil, reason: nil) if rbs_method(owner, side, @name)

        Landing.new(kind: :absent, target: nil, reason: nil)
      end

      def project?(owner) = @scope.known_user_class?(owner) || @scope.discovered_classes.key?(owner)

      def forwards?(owner, side)
        return rbs_forwards?(owner, side) unless project?(owner)

        definers = Reflection.method_definers(owner, :method_missing, kind: side, scope: @scope, sites: @sites)
        return true unless definers.targets.empty?

        definers.candidate_set.externals.any? do |entry, standing|
          standing != :declares || entry.candidates.any? { |candidate| rbs_forwards?(candidate, side) }
        end
      end

      def rbs_forwards?(owner, side)
        definition = rbs_method(owner, side, :method_missing)
        !definition.nil? && definition.implemented_in.to_s.delete_prefix("::") != "BasicObject"
      end

      def rbs_method(owner, side, name)
        if side == :singleton
          Reflection.singleton_method_definition(owner, name, scope: @scope)
        else
          Reflection.instance_method_definition(owner, name, scope: @scope)
        end
      end
    end
  end
end
