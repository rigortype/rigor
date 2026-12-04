# frozen_string_literal: true

module Rigor
  module References
    # ADR-136 WD2 — the family `F(n)`: the override-connected component of the definer under the cursor. `H` is the
    # ancestors and project descendants of every class or module side in `F`, and the project ancestors of those
    # descendants (a module a subclass includes overrides the definer for that subclass); `F` is the sides in `H`
    # that define or declare `n` on that side, to a fixpoint. An ancestor that does not define `n` does not pull its
    # other descendants in, so a shared `ApplicationRecord` does not join every model's `title` into one family.
    #
    # A side is `[name, side]` ({ReverseAncestry}). A module whose `def n` `module_function` covers has both sides
    # in the family; one that extends itself reaches its singleton side as a descendant already.
    class Family
      # How many sides `H` may hold before the computation stops and the family is reported `truncated`.
      LIMIT = 2000

      # - `definers` — `F`, the sides that define `n`;
      # - `hierarchy` — `H`, `F` included;
      # - `open_members` — the module sides of `F` whose includer set is open ({ReverseAncestry#open?});
      # - `truncated` — the computation stopped at {LIMIT}, or a chain it read was cut.
      Result = Data.define(:name, :definers, :hierarchy, :open_members, :truncated) do
        def member?(owner, side) = definers.include?([owner, side])

        def related?(owner, side) = hierarchy.include?([owner, side])
      end

      # @param seeds — the sides of the definer under the cursor.
      # @param both_sides — the modules whose `def n` `module_function` covers.
      def self.of(seeds, name:, scope:, ancestry:, both_sides: Set.new)
        new(name.to_sym, scope, ancestry, both_sides).compute(seeds)
      end

      def initialize(name, scope, ancestry, both_sides)
        @name = name
        @scope = scope
        @ancestry = ancestry
        @both_sides = both_sides
      end

      def compute(seeds)
        members = Set.new(seeds.flat_map { |owner, side| with_other_side(owner, side) })
        hierarchy = Set.new
        loop do
          hierarchy = hierarchy_of(members)
          break if hierarchy.size > LIMIT

          grown = members | hierarchy.select { |owner, side| defines?(owner, side) }
                                     .flat_map { |owner, side| with_other_side(owner, side) }
          break if grown.size == members.size

          members = grown
        end
        result(members, hierarchy)
      end

      private

      def hierarchy_of(members)
        found = members.each_with_object(Set.new(members)) do |(owner, side), sides|
          sides.merge(@ancestry.ancestors(owner, side))
          @ancestry.descendants(owner, side).each do |below|
            sides << below
            sides.merge(@ancestry.ancestors(*below))
          end
        end
        found.merge(implicit_tail) if members.any? { |owner, side| side == :instance && !@ancestry.module?(owner) }
        found
      end

      def result(members, hierarchy)
        open = members.select { |owner, _side| @ancestry.open?(owner) }
        Result.new(name: @name, definers: members.freeze, hierarchy: hierarchy.freeze, open_members: open.freeze,
                   truncated: hierarchy.size > LIMIT || @ancestry.truncated?)
      end

      # `Object`, `Kernel` and `BasicObject` where the project defines the name on one (a top-level `def` is
      # `Object`'s): every class's chain ends in them, though no table lists them on it.
      def implicit_tail
        @implicit_tail ||= Reflection.implicit_tail_definers(@name, scope: @scope).map { |id| [id.owner, id.side] }
      end

      def with_other_side(owner, side)
        return [[owner, side]] unless @both_sides.include?(owner)

        [[owner, :instance], [owner, :singleton]]
      end

      # The `:site` question's predicate (`DefinerCandidates.records?`): a `def` the def tables hold, or a row of the
      # existence table (an `attr_*`, an alias, a literal `define_method`).
      def defines?(owner, side)
        if side == :singleton
          !@scope.singleton_def_for(owner, @name).nil? || @scope.discovered_method?(owner, @name, :singleton)
        else
          !@scope.user_def_for(owner, @name).nil? || @scope.discovered_method?(owner, @name, :instance)
        end
      end
    end
  end
end
