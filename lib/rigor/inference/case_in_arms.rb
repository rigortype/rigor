# frozen_string_literal: true

require "prism"

require_relative "untyped_rejoin"

module Rigor
  module Inference
    # Issue #4376 — whether a `case ... in` with no `else` may answer no `nil` in value position. An unmatched one
    # raises `NoMatchingPatternError`, but `ExpressionTyper` types its arms under the enclosing scope: an arm sees
    # neither its pattern's captures nor anything its clause rebinds or mutates, and the `nil` is what keeps a stale
    # reading from being judged. So it is dropped only where nothing can have changed before an arm's value is read:
    # no clause has a guard, no pattern captures a local already bound, and each body is empty or one {.plain?}
    # expression.
    module CaseInArms
      # The nodes a plain expression is made of. A write, a block, a statement list of two, and every form not listed
      # here make the expression not plain.
      PLAIN_NODES = Set[
        Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode,
        Prism::SymbolNode, Prism::RegularExpressionNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode,
        Prism::SelfNode, Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode,
        Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode, Prism::ConstantReadNode,
        Prism::ConstantPathNode, Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode,
        Prism::EmbeddedStatementsNode, Prism::StatementsNode, Prism::ParenthesesNode, Prism::ArrayNode,
        Prism::HashNode, Prism::KeywordHashNode, Prism::AssocNode, Prism::RangeNode, Prism::AndNode, Prism::OrNode,
        Prism::CallNode, Prism::ArgumentsNode
      ].freeze
      private_constant :PLAIN_NODES

      module_function

      # `node` is a `Prism::CaseMatchNode` and `scope` the scope its value is typed under.
      def nil_free?(node, scope)
        patterns = node.conditions.map(&:pattern)
        return false if patterns.any? { |pattern| pattern.is_a?(Prism::IfNode) || pattern.is_a?(Prism::UnlessNode) }
        return false if UntypedRejoin.written_locals(patterns).any? { |name| scope.local(name) }

        node.conditions.all? { |clause| clause.statements.nil? || plain?(clause.statements) }
      end

      def plain?(node)
        return false unless PLAIN_NODES.include?(node.class)
        return false if node.is_a?(Prism::StatementsNode) && node.body.size > 1

        node.compact_child_nodes.all? { |child| plain?(child) }
      end
      private_class_method :plain?
    end
  end
end
