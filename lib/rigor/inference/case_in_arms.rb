# frozen_string_literal: true

require "prism"

module Rigor
  module Inference
    # Issue #4376 — whether a `case ... in` with no `else` may answer no `nil` in value position. An unmatched one
    # raises `NoMatchingPatternError`, but `ExpressionTyper` types its arms under the enclosing scope: an arm sees
    # neither its pattern's bindings nor anything the `case` rebinds or mutates, and the `nil` is what keeps such a
    # stale reading from being judged. So it is dropped only where no clause has a guard and each body is empty or one
    # {.plain?} expression, whose value reads nothing the enclosing scope holds.
    module CaseInArms
      # The nodes a plain expression is made of, beside a local read and a call, which {.plain?} admits only in part.
      # A variable, `self` or constant read, a write, a block, `yield`, `super`, `$~`, `$1` and every other form not
      # listed here make the expression not plain.
      PLAIN_NODES = Set[
        Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode,
        Prism::SymbolNode, Prism::RegularExpressionNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode,
        Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode, Prism::EmbeddedStatementsNode,
        Prism::StatementsNode, Prism::ParenthesesNode, Prism::ArrayNode, Prism::HashNode, Prism::KeywordHashNode,
        Prism::AssocNode, Prism::RangeNode, Prism::AndNode, Prism::OrNode, Prism::ArgumentsNode
      ].freeze
      private_constant :PLAIN_NODES

      module_function

      # `node` is a `Prism::CaseMatchNode` and `scope` the scope its value is typed under.
      def nil_free?(node, scope)
        node.conditions.all? do |clause|
          pattern = clause.pattern
          next false if pattern.is_a?(Prism::IfNode) || pattern.is_a?(Prism::UnlessNode)

          clause.statements.nil? || plain?(clause.statements, scope)
        end
      end

      # A local read is plain where `scope` does not bind the name (a pattern's capture), and a call where it has a
      # receiver and no block: the receiver and the arguments are asked the same.
      def plain?(node, scope)
        case node
        when Prism::LocalVariableReadNode then return scope.local(node.name).nil?
        when Prism::CallNode then return false if node.receiver.nil?
        when Prism::StatementsNode then return false if node.body.size > 1
        else return false unless PLAIN_NODES.include?(node.class)
        end

        node.compact_child_nodes.all? { |child| plain?(child, scope) }
      end
      private_class_method :plain?
    end
  end
end
