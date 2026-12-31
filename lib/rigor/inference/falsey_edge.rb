# frozen_string_literal: true

require "prism"

module Rigor
  module Inference
    # Issue #4165 — a `Data` / `Struct` instance is never falsey, yet the falsey fragment of `a && b` keeps it, so the
    # type of the operator may name an instance no run returns. The types stay as they are. The typer records, for the
    # `&&` node, the members that are there through that edge alone, and `def.return-type-mismatch` declines a mismatch
    # that rests on them. It is a fact about the node and not about a binding, so it lives in the node-keyed side table
    # of {SequenceDoubt} (`Scope#sequence_doubts`): no scope differs because of an `&&`.
    module FalseyEdge
      NONE = [].freeze
      private_constant :NONE

      module_function

      # Records the instances of `skipped`, the left operand's falsey fragment, that `taken`, the right operand's type,
      # does not hold. An `||` skips on its truthy edge, which a plain instance does take, so it records nothing. A node
      # typed again replaces its record, with an empty one where the fragment no longer holds an instance.
      def record(node, skipped, taken, scope)
        return unless node.instance_of?(Prism::AndNode)

        if members(skipped).any? { |type| instance?(type) }
          only = members(skipped).select { |type| instance?(type) } - members(taken)
          scope.record_falsey_edge(node, only.freeze)
        elsif scope.falsey_edge_members(node)
          scope.record_falsey_edge(node, NONE)
        end
      end

      def members(type) = type.is_a?(Type::Union) ? type.members : [type]

      def instance?(type) = type.is_a?(Type::DataInstance) || type.is_a?(Type::StructInstance)
    end
  end
end
