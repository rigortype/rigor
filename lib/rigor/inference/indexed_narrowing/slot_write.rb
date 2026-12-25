# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../../effects/object_effects"
require_relative "../unknown_store_widening"

module Rigor
  module Inference
    module IndexedNarrowing
      # Issue #4151 — what a store or mutator the evaluator ran on a receiver leaves of each slot fact of it. The write
      # drops the fact, so the slot reads the receiver's element type, unless all of these hold, and then the fact is
      # floored to `Dynamic[top]` ({SlotNarrowingEscape.floor}):
      #
      # - the recorded fact cannot be `nil`;
      # - the receiver's element read at that key may be `nil`, so that dropping the fact would report a slot the `||=`
      #   filled;
      # - the write is not proven able to leave the slot empty or holding another element:
      #   - **a mutator** ({.mutator}) is so proven where the {Effects::ObjectEffects} row of a carrier class and
      #     selector lists `removes`, `reorders` or `replaces` under `receiver`, or `rewrites` without `adds` (a `Hash`
      #     removal of `nil` values, or of literal keys other than the slot's, excepted), or where the table projects
      #     the selector as moving later indexes ({POSITION_SHIFTING_ADDERS});
      #   - **an index store** ({.store}) where the stored value may be `nil` or is absent, or the store splices.
      #
      # A presence guard's fact (a non-literal key) is not a slot fact and is dropped.
      #
      # The constants {.mutator} and {.store} reach at run time, {SlotNarrowingEscape}, {KeyPresenceGuard} and
      # {MethodDispatcher}, load this module's namespace, so none is required here.
      module SlotWrite
        # By carrier class, the adders that move every later index.
        POSITION_SHIFTING_ADDERS = Ractor.make_shareable(
          Effects::ObjectEffects.sets_by_class(:position_shifting_adders)
        )
        LITERAL_KEYS = [Symbol, String, Integer].freeze
        EMPTYING_WRITES = %w[removes reorders replaces].freeze
        private_constant :LITERAL_KEYS, :EMPTYING_WRITES
        # The receiver kind under which {Scope}'s slot table remembers a slot a write left filled.
        FILLED = { local: :filled_local, ivar: :filled_ivar }.freeze

        module_function

        # Whether `value` reads a literal slot remembered as filled.
        def filled_read?(value, scope)
          return false if scope.indexed_narrowings.empty?
          return false unless value.is_a?(Prism::CallNode) && value.name == :[] && value.block.nil?

          arguments = value.arguments&.arguments
          return false unless arguments&.size == 1

          kind, name, key = IndexedNarrowing.stable_address(value.receiver, arguments.first)
          !kind.nil? && !scope.indexed_narrowing(FILLED.fetch(kind), name, key).nil?
        end

        def mutator(scope, receiver, receiver_node, selector, arguments)
          return scope unless slots?(scope, receiver)

          classes = carrier_classes(scope.type_of(receiver_node))
          settle(scope, receiver, receiver_node) do |key|
            classes.any? { |klass| drops?(klass, selector, arguments, key) }
          end
        end

        # `stored` is the type the store writes; nil reads it from the last argument of a `[]=` call, which
        # `h.[]=()` does not have.
        def store(scope, receiver, node, indexes, stored)
          return scope unless slots?(scope, receiver)

          classes = carrier_classes(scope.type_of(node.receiver))
          stored ||= node.arguments && scope.type_of(node.arguments.arguments.last)
          dropped = stored.nil? || KeyPresenceGuard.value_may_be_nil?(stored) ||
                    classes.any? { |klass| splices?(klass, indexes, scope) }
          settle(scope, receiver, node.receiver) { dropped }
        end

        def slots?(scope, (kind, name))
          table = scope.indexed_narrowings
          return false if table.empty?

          table.each_key do |slot|
            return true if slot.receiver_name == name && [kind, FILLED.fetch(kind)].include?(slot.receiver_kind)
          end
          false
        end

        # Each fact of `receiver`: floored where it cannot be `nil`, the block answers false for its literal key and the
        # element read may be `nil`; dropped otherwise.
        def settle(scope, (kind, name), receiver_node)
          scope.indexed_narrowings.reduce(scope) do |acc, (slot, fact)|
            next acc unless slot.receiver_name == name
            if slot.receiver_kind == FILLED.fetch(kind)
              next yield(slot.key) ? acc.without_indexed_narrowing(slot.receiver_kind, name, slot.key) : acc
            end
            next acc unless slot.receiver_kind == kind

            if LITERAL_KEYS.include?(slot.key.class) && !KeyPresenceGuard.value_may_be_nil?(fact) &&
               !yield(slot.key) && element_may_be_nil?(scope, receiver_node, slot.key)
              acc.without_indexed_narrowing(kind, name, slot.key)
                 .with_indexed_narrowing(FILLED.fetch(kind), name, slot.key, fact)
            else
              acc.without_indexed_narrowing(kind, name, slot.key)
            end
          end
        end

        # Whether `receiver[key]`, read without its narrowing, may be `nil`. A read the engine does not type, and a
        # `Dynamic` one, is not.
        def element_may_be_nil?(scope, receiver_node, key)
          arguments = [Type::Combinator.constant_of(key)]
          members(scope.type_of(receiver_node)).any? do |member|
            read = MethodDispatcher.dispatch(receiver_type: member, method_name: :[], arg_types: arguments,
                                             environment: scope.environment, scope: scope)
            KeyPresenceGuard.value_may_be_nil?(read)
          end
        end

        def members(type) = type.is_a?(Type::Union) ? type.members : [type]

        def carrier_classes(type)
          members(type).filter_map { |member| UnknownStoreWidening.carrier_class(member) }
        end

        def drops?(klass, selector, arguments, key)
          row = Effects::ObjectEffects.row(klass, selector)
          return false if row.nil?
          return true if POSITION_SHIFTING_ADDERS[klass]&.include?(selector)

          writes = row.values("receiver")
          return false unless writes.intersect?(EMPTYING_WRITES) ||
                              (writes.include?("rewrites") && !writes.include?("adds"))

          !(klass == "Hash" && leaves_filled_slot?(row, arguments, key))
        end

        # Whether a `Hash` removal cannot take out the slot at `key`, which holds no `nil`: the row removes `nil` values
        # only, or only what equals an argument and every argument is a literal key other than `key`.
        def leaves_filled_slot?(row, arguments, key)
          return true if row.values("removes") == ["nil"]
          return false unless row.values("removes") == ["argument"]

          arguments.all? do |argument|
            other = IndexedNarrowing.stable_key(argument)
            !other.nil? && other != key
          end
        end

        # Whether a store may move the elements around the one it writes: on an `Array`, one given a start and a length,
        # a splat or a `Range`. No slot is recorded on any carrier but `Hash` and `Array`
        # ({IndexedNarrowing.verbatim_slot?}).
        def splices?(klass, indexes, scope)
          klass == "Array" && (indexes.size != 1 || range_index?(indexes.first, scope))
        end

        def range_index?(node, scope)
          return true if node.is_a?(Prism::SplatNode)

          members(scope.type_of(node)).any? do |member|
            (member.is_a?(Type::Constant) && member.value.is_a?(::Range)) ||
              (member.is_a?(Type::Nominal) && member.class_name == "Range")
          end
        end
      end
    end
  end
end
