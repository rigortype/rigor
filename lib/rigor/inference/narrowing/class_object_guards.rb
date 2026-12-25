# frozen_string_literal: true

require_relative "../../type"

module Rigor
  module Inference
    module Narrowing
      # Issue #4239 — the two edges of a comparison between a value made of class objects and the class object a
      # constant names: `c == K`, `c.equal?(K)`, `c.eql?(K)`, `c <= K`, `c < K`, `c >= K`, `c > K`.
      #
      # A class-object type is an upper bound (`docs/type-specification/rbs-compatible-types.md`): `singleton(M)`
      # holds `M` or any class object below it, and only the constant operand `K` is one known object. So a member
      # leaves an edge only when no class object at or below `M` can take that edge, and nothing here reads a
      # member as "exactly `M`": the falsey edge of `c == K` keeps the member that is `K`, because a value typed
      # `singleton(Hash)` that is not `Hash` is a subclass the type cannot name.
      #
      # A pure function of its arguments. Which comparisons it is asked about (an exact class constant, a bound
      # local, the built-in operator) is {Narrowing}'s side; how two names stand to each other is the caller's
      # block, which {ClassRelation.ordering} answers in the engine.
      module ClassObjectGuards
        KEEP_ALL = { equal: :keep, subclass: :keep, superclass: :keep, disjoint: :keep, unknown: :keep }.freeze
        private_constant :KEEP_ALL

        # `TABLE[operator][edge][relation]`, the relation being the member's class to `K` (`:subclass` is "below
        # `K`"): `:keep` leaves the member, `:drop` removes it, `:exact` answers `singleton(K)`. `:value` is a
        # `nil`, `true` or `false` member, which only the identity row takes; an operator whose rows lack it
        # declines the guard. Every `:drop` on a truthy edge rests on a positive edge with antisymmetry or on a
        # proven `:disjoint`; every `:drop` on a falsey edge rests on a positive edge alone.
        TABLE = {
          :== => {
            truthy: { equal: :exact, subclass: :drop, superclass: :exact, disjoint: :drop, unknown: :exact,
                      value: :drop }.freeze,
            falsey: KEEP_ALL.merge(value: :keep).freeze
          }.freeze,
          :<= => {
            truthy: { equal: :keep, subclass: :keep, superclass: :exact, disjoint: :drop, unknown: :keep }.freeze,
            falsey: { equal: :drop, subclass: :drop, superclass: :keep, disjoint: :keep, unknown: :keep }.freeze
          }.freeze,
          :< => {
            truthy: { equal: :keep, subclass: :keep, superclass: :exact, disjoint: :drop, unknown: :keep }.freeze,
            falsey: { equal: :keep, subclass: :drop, superclass: :keep, disjoint: :keep, unknown: :keep }.freeze
          }.freeze,
          :>= => {
            truthy: { equal: :keep, subclass: :drop, superclass: :keep, disjoint: :drop, unknown: :keep }.freeze,
            falsey: KEEP_ALL
          }.freeze,
          :> => {
            truthy: { equal: :drop, subclass: :drop, superclass: :keep, disjoint: :drop, unknown: :keep }.freeze,
            falsey: KEEP_ALL
          }.freeze
        }.freeze

        VALUE_CLASSES = %w[NilClass TrueClass FalseClass].freeze
        private_constant :VALUE_CLASSES

        module_function

        # @param type — the tested value's type.
        # @param class_name — `K`, the class the constant operand names.
        # @param operator — `:==` (which `equal?` and `eql?` share), `:<=`, `:<`, `:>=` or `:>`, read as
        #   "value OPERATOR `K`".
        # @yield a member's class name; answers its relation to `K` in {ClassRelation.ordering}'s vocabulary.
        # @return `[truthy, falsey]`, or nil when a member is neither a class object nor, for `:==`, `nil`, `true`
        #   or `false`: the guard is then left alone.
        def edges(type, class_name, operator, &)
          rows = TABLE[operator]
          return nil if rows.nil?

          members = type.is_a?(Type::Union) ? type.members : [type]
          relations = members.map { |member| member_relation(member, &) }
          return nil unless relations.all? { |relation| rows[:truthy].key?(relation) }

          %i[truthy falsey].map { |edge| edge_type(members, relations, rows[edge], class_name) }
        end

        def member_relation(member)
          case member
          when Type::Singleton then yield(member.class_name)
          when Type::Constant then :value if [nil, true, false].include?(member.value)
          when Type::Nominal then :value if VALUE_CLASSES.include?(member.class_name) && member.type_args.empty?
          end
        end

        def edge_type(members, relations, row, class_name)
          kept = members.zip(relations).filter_map do |member, relation|
            case row.fetch(relation)
            when :keep then member
            when :exact then Type::Combinator.singleton_of(class_name)
            end
          end
          Type::Combinator.union(*kept)
        end

        private_class_method :member_relation, :edge_type
      end
    end
  end
end
