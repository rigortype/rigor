# frozen_string_literal: true

require "prism"

require_relative "../../type"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #3333 — an out-of-range `[]` / `at` / one-argument `slice` with a `Constant[Integer]` on a Tuple, which
      # Ruby answers with nil (`fetch` raises and is not one). {ShapeDispatch} asks {.index_read?} first and returns
      # {.answer}: the projection's every-element union plus `nil` (the maintainer's ruling, 2026-11-30), only on a
      # receiver the mutation census vouches for ({.census_vouched?}). Anywhere else, and on an empty Tuple, whose
      # projection names no element, it declines to the projection's nil-free answer.
      module TupleOutOfRange
        READS = Set[:[], :slice, :at].freeze
        # A global, ivar, cvar or constant can be mutated where no census of this file looks, so its Tuple may be
        # stale, and an added `nil` there reports `possible-nil-receiver` on correct code.
        UNVOUCHED_RECEIVERS = [Prism::GlobalVariableReadNode, Prism::InstanceVariableReadNode,
                               Prism::ClassVariableReadNode, Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        private_constant :READS, :UNVOUCHED_RECEIVERS

        module_function

        def index_read?(receiver, method_name, args)
          return false unless receiver.is_a?(Type::Tuple) && READS.include?(method_name) && args.size == 1

          index = args.first
          return false unless index.is_a?(Type::Constant) && index.value.is_a?(Integer)

          size = receiver.elements.size
          index.value >= size || index.value < -size
        end

        # The read's answer, or nil to defer.
        def answer(tuple, call_node)
          return nil if tuple.elements.empty? || !census_vouched?(call_node)

          Type::Combinator.union(*tuple.elements, Type::Combinator.constant_of(nil))
        end

        # A local read, a literal, or a call's or other expression's result (a parenthesised one read through); not
        # a receiver {UNVOUCHED_RECEIVERS} names, and not a call with no node to read.
        def census_vouched?(call_node)
          receiver = call_node.receiver if call_node.respond_to?(:receiver)
          receiver = receiver.body.body.first while single_parenthesised?(receiver)
          !receiver.nil? && UNVOUCHED_RECEIVERS.none? { |kind| receiver.is_a?(kind) }
        end

        def single_parenthesised?(node)
          node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.size == 1
        end
      end
    end
  end
end
