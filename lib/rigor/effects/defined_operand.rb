# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"

module Rigor
  module Effects
    # Which calls in the operand of a `defined?` Ruby does not run (issue #4441). {UnitScan} reads the operand as any
    # other code; this only says where a missing typer record leaves nothing unknown.
    #
    # `defined?(operand)` runs the receiver of a call and neither the call nor its block. It asks the same of each
    # argument and of each element of an array or hash, runs the parent of a constant path, and runs nothing of any
    # other expression.
    module DefinedOperand
      module_function

      # Adds the `CallNode`s of `operand` that do not run to `found`, a Set compared by identity.
      def collect_uncalled(operand, found)
        case operand
        when Prism::CallNode
          found << operand
          operand.arguments&.arguments&.each { |argument| collect_uncalled(argument, found) }
          collect_all(operand.block, found)
        when Prism::ParenthesesNode, Prism::BeginNode
          statement = sole_statement(operand)
          statement ? collect_uncalled(statement, found) : collect_all(operand, found)
        when Prism::ArrayNode, Prism::HashNode, Prism::KeywordHashNode, Prism::AssocNode
          operand.compact_child_nodes.each { |child| collect_uncalled(child, found) }
        when Prism::ConstantPathNode then nil
        else collect_all(operand, found)
        end
      end

      # The one statement of a `( … )` or `begin … end`, or nil.
      def sole_statement(node)
        statements = node.is_a?(Prism::BeginNode) ? node.statements : node.body
        statements.body.first if statements.is_a?(Prism::StatementsNode) && statements.body.one?
      end

      def collect_all(node, found)
        return if node.nil?

        found << node if node.is_a?(Prism::CallNode)
        node.rigor_each_child { |child| collect_all(child, found) }
      end

      private_class_method :sole_statement, :collect_all
    end
  end
end
