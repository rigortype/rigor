# frozen_string_literal: true

require_relative "../type"
require_relative "multi_target_binder"
require_relative "method_dispatcher"
require_relative "array_conversion"
require_relative "block_signature"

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
    # `to_ary` ({ArrayConversion.array_conversion_free?}); otherwise {.slots} answers nil and the
    # index binds the `Dynamic[top]` floor.
    #
    # `StatementEvaluator` asks {.element_type} for the value a multi-target or splat index binds from, and hands
    # {.bind} back to it when that value is a signature; {.bind} binds each slot through the evaluator's own
    # single-index binder, the block it is given.
    module ForYieldSlots
      module_function

      # The value a multi-target or splat index over `coll_type`'s declared `each` binds from: the tuple of a
      # fixed-arity block's positionals (its one positional alone), the signature of any other block, or
      # `structural` when the block declares no positional.
      #
      # A block that declares a keyword receives it as a trailing positional Hash (`yield :s, k: "x"` binds
      # `for a, b` to `b = {k: "x"}`), which no positional slot states, so the whole index binds `Dynamic[top]`.
      def element_type(coll_type, structural, scope)
        signature = MethodDispatcher.expected_block_signature(
          receiver_type: coll_type, method_name: :each, arg_types: [], environment: scope.environment, scope: scope
        )
        return structural if signature.nil?
        return Type::Combinator.untyped if signature.keywords
        return signature unless signature.fixed_arity?

        params = signature.required
        return structural if params.empty?

        params.size == 1 ? params.first : Type::Combinator.tuple_of(*params)
      end

      def signature?(value) = value.is_a?(BlockSignature)

      # Binds `index_node` (a `MultiTargetNode` or a bare `SplatNode`) from `signature`, each slot through
      # `bind_one.(target, type, scope)`. Where {.slots} cannot read the slots, the whole index binds `Dynamic[top]`.
      def bind(index_node, signature, scope, &bind_one)
        lefts, rest, rights =
          if index_node.is_a?(Prism::SplatNode)
            [[], index_node, []]
          else
            [index_node.lefts, index_node.rest, index_node.rights]
          end
        fronts, rest_type, backs = slots(signature, lefts.size, rights.size, scope)
        return bind_one.call(index_node, Type::Combinator.untyped, scope) if fronts.nil?

        scope = lefts.each_with_index.reduce(scope) { |acc, (target, i)| bind_one.call(target, fronts[i], acc) }
        scope = bind_rest(rest, rest_type, scope, &bind_one) if rest
        rights.each_with_index.reduce(scope) { |acc, (target, i)| bind_one.call(target, backs[i], acc) }
      end

      # A variable rest binds the rest type; any other splat (`*h[:a]`, `*x.r`) binds as a bare splat index of
      # `Dynamic[top]`, which widens its receiver. An implicit rest (`for a, in`) binds nothing.
      def bind_rest(rest, rest_type, scope, &bind_one)
        return scope unless rest.is_a?(Prism::SplatNode)

        case rest.expression
        when Prism::LocalVariableTargetNode, Prism::InstanceVariableTargetNode,
             Prism::ClassVariableTargetNode, Prism::GlobalVariableTargetNode
          bind_one.call(rest.expression, rest_type, scope)
        else
          bind_one.call(rest, Type::Combinator.untyped, scope)
        end
      end

      # The `signature` must not be fixed-arity.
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
          !class_name.nil? && ArrayConversion.array_conversion_free?(class_name, scope)
        end
      end
    end
  end
end
