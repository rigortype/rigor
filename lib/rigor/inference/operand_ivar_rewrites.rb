# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"

module Rigor
  module Inference
    # Issue #4501 — the instance variables a statement call's operands write after the self-calls in them ran. The
    # reset past those calls ({InterveningIvarReset.after_operands}) leaves such a variable at the value written:
    # `(@rows ||= build).each { … }` leaves `@rows` at what `build` returned, whatever `build` did to it.
    module OperandIvarRewrites
      # The writes of one instance variable that run their value first.
      VALUE_WRITES = Set[
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode,
        Prism::InstanceVariableOperatorWriteNode
      ].freeze
      # Code that may go on with a write in it not run, since it rescues an exception the value raised.
      RESCUING_NODES = Set[Prism::RescueModifierNode, Prism::BeginNode].freeze
      private_constant :VALUE_WRITES, :RESCUING_NODES

      module_function

      # The names each of `calls` sits in the value written to, as a `Set`. A call found in no operand, or a write
      # under a `rescue` in the operands, names nothing.
      def after_all(operands, calls)
        names = {}.compare_by_identity
        calls.each { |call| names[call] = Set.new }
        operands.each { |operand| collect(operand, Set.new, false, names) }
        names.each_value.reduce(:&)
      end

      def collect(node, written, rescued, names)
        names[node] = written if names.key?(node)
        rescued ||= RESCUING_NODES.include?(node.class)
        written |= [node.name] if !rescued && VALUE_WRITES.include?(node.class)
        node.rigor_each_child { |child| collect(child, written, rescued, names) }
      end
      private_class_method :collect
    end
  end
end
