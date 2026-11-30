# frozen_string_literal: true

require_relative "../type"
require_relative "multi_target_binder"

module Rigor
  module Inference
    # Issue #3265 — the slot types a multi-target or splat `for` index (`for a, *s in e`) reads from an `each`
    # whose block receives a varying number of values: one declaring optional, rest or trailing positionals
    # (`{ (Symbol, *Integer) -> void }`). A fixed-arity block yields a value list the `for` path types as one
    # tuple; a varying one has no tuple, and the closed tuple of its leading positionals bound `s` to `[]`.
    #
    # `for` assigns what the block receives as `index = values`, where `values` is the one yielded value, or the
    # array of all of them when the block receives more than one. So:
    #
    # - a front slot inside the required positionals reads that positional's type; every value list starts
    #   with them;
    # - the rest reads `Array` of everything that can land there: the required positionals from its start on
    #   and every optional, rest and trailing one;
    # - a back slot reads its trailing positional when every value list is long enough to keep it apart from
    #   the fronts;
    # - every other slot reads `Dynamic[top]`, never `nil`: a slot past the required positionals holds a value
    #   or `nil` depending on how many values the block received.
    #
    # When the block may receive a single value (fewer than two required and trailing positionals), Ruby
    # destructures that value itself, so the slots above hold only when no declared type has an implicit
    # `to_ary` ({MethodDispatcher::RbsDispatch.array_conversion_free?}); otherwise {.slots} answers nil and the
    # index binds the `Dynamic[top]` floor.
    module ForYieldSlots
      module_function

      # @param signature [MethodDispatcher::RbsDispatch::BlockSignature] a signature that is not fixed-arity.
      # @return `[fronts, rest, backs]`, or nil when the slots cannot be read.
      def slots(signature, front_count, back_count, scope)
        required = signature.required
        trailing = signature.trailing
        always = required.size + trailing.size
        return nil if always < 2 && !all_conversion_free?(signature, scope)

        untyped = Type::Combinator.untyped
        fronts = Array.new(front_count) { |i| required.fetch(i, untyped) }
        backs =
          if back_count <= trailing.size && front_count + back_count <= always
            trailing.last(back_count)
          else
            Array.new(back_count) { untyped }
          end
        [fronts, rest_type(signature, front_count), backs]
      end

      # Every value at or past position `front_count` is one of the required positionals from there on or an
      # optional, rest or trailing one, so the rest holds `Array` of their union wherever its back slots cut it.
      def rest_type(signature, front_count)
        element = Type::Combinator.union(*signature.required.drop(front_count), *signature.optional,
                                         *[signature.rest].compact, *signature.trailing)
        Type::Combinator.nominal_of("Array", type_args: [element])
      end

      def all_conversion_free?(signature, scope)
        types = [*signature.required, *signature.optional, *[signature.rest].compact, *signature.trailing]
        types.all? do |type|
          class_name = MultiTargetBinder.conversion_class_name(type)
          !class_name.nil? && MethodDispatcher::RbsDispatch.array_conversion_free?(class_name, scope)
        end
      end
    end
  end
end
