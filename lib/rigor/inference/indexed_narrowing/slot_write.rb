# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../../effects/object_effects"
require_relative "../unknown_store_widening"

module Rigor
  module Inference
    module IndexedNarrowing
      # Issue #4151 — what a store or mutator the evaluator ran on a receiver leaves of each slot fact of it. A fact is
      # floored to `Dynamic[top]` ({SlotNarrowingEscape.floor}), and dropped — so the slot reads the receiver's declared
      # value type — only where the write is proven able to leave the slot empty or holding another element:
      #
      # - **a mutator** ({.mutator}): the {Effects::ObjectEffects} row of the receiver's carrier class and selector
      #   lists `removes`, `reorders` or `replaces` under `receiver`, or `rewrites` without `adds`, and is not a `Hash`
      #   removal of literal keys other than the slot's; or the selector is one the table projects as moving later
      #   indexes ({POSITION_SHIFTING_ADDERS});
      # - **an index store** ({.store}): the stored value may be `nil`, or the store splices.
      #
      # A selector with no row and a receiver of no core carrier floor. A presence guard's fact (a non-literal key) is
      # not a slot fact and is dropped.
      #
      # Both constants {.mutator} and {.store} reach at run time, {SlotNarrowingEscape} and {KeyPresenceGuard}, load
      # this module's namespace, so neither is required here.
      module SlotWrite
        # By carrier class, the adders that move every later index.
        POSITION_SHIFTING_ADDERS = Ractor.make_shareable(
          Effects::ObjectEffects.sets_by_class(:position_shifting_adders)
        )
        LITERAL_KEYS = [Symbol, String, Integer].freeze
        EMPTYING_WRITES = %w[removes reorders replaces].freeze
        private_constant :LITERAL_KEYS, :EMPTYING_WRITES

        module_function

        def mutator(scope, receiver, receiver_node, selector, arguments)
          return scope unless slots?(scope, receiver)

          classes = carrier_classes(scope.type_of(receiver_node))
          settle(scope, receiver) { |key| classes.any? { |klass| drops?(klass, selector, arguments, key) } }
        end

        # `stored` is the type the store writes; nil reads it from the last argument of a `[]=` call.
        def store(scope, receiver, node, indexes, stored)
          return scope unless slots?(scope, receiver)

          classes = carrier_classes(scope.type_of(node.receiver))
          stored ||= scope.type_of(node.arguments.arguments.last)
          dropped = !classes.empty? &&
                    (KeyPresenceGuard.value_may_be_nil?(stored) ||
                     classes.any? { |klass| splices?(klass, indexes, scope) })
          settle(scope, receiver) { dropped }
        end

        def slots?(scope, (kind, name))
          table = scope.indexed_narrowings
          return false if table.empty?

          table.each_key { |slot| return true if slot.receiver_kind == kind && slot.receiver_name == name }
          false
        end

        # Each fact of `receiver`, dropped where the block answers true for its literal key and floored otherwise.
        def settle(scope, (kind, name))
          scope.indexed_narrowings.each_key.reduce(scope) do |acc, slot|
            next acc unless slot.receiver_kind == kind && slot.receiver_name == name

            if !LITERAL_KEYS.include?(slot.key.class) || yield(slot.key)
              acc.without_indexed_narrowing(kind, name, slot.key)
            else
              acc.with_indexed_narrowing(kind, name, slot.key, SlotNarrowingEscape.floor)
            end
          end
        end

        def carrier_classes(type)
          members = type.is_a?(Type::Union) ? type.members : [type]
          members.filter_map { |member| UnknownStoreWidening.carrier_class(member) }
        end

        def drops?(klass, selector, arguments, key)
          row = Effects::ObjectEffects.row(klass, selector)
          return false if row.nil?
          return true if POSITION_SHIFTING_ADDERS[klass]&.include?(selector)

          writes = row.values("receiver")
          return false unless writes.intersect?(EMPTYING_WRITES) ||
                              (writes.include?("rewrites") && !writes.include?("adds"))

          !(klass == "Hash" && removes_other_keys?(row, arguments, key))
        end

        # Whether the row takes out only what equals an argument, and every argument is a literal key other than `key`.
        def removes_other_keys?(row, arguments, key)
          return false unless row.values("removes") == ["argument"]

          arguments.all? do |argument|
            other = IndexedNarrowing.stable_key(argument)
            !other.nil? && other != key
          end
        end

        # Whether a store may move the elements around the one it writes: any store into a `String`, and on an `Array`
        # one given a start and a length, a splat or a `Range`.
        def splices?(klass, indexes, scope)
          case klass
          when "Hash" then false
          when "Array" then indexes.size != 1 || range_index?(indexes.first, scope)
          else true
          end
        end

        def range_index?(node, scope)
          return true if node.is_a?(Prism::SplatNode)

          type = scope.type_of(node)
          members = type.is_a?(Type::Union) ? type.members : [type]
          members.any? do |member|
            (member.is_a?(Type::Constant) && member.value.is_a?(::Range)) ||
              (member.is_a?(Type::Nominal) && member.class_name == "Range")
          end
        end
      end
    end
  end
end
