# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../operand_effects"
require_relative "complements"

module Rigor
  module Inference
    module Narrowing
      # The `in` patterns whose edges say something about the subject: a bare class (ADR-47 WD3a) and a value pattern
      # of literals alone (issue #4255). Plain functions on Prism nodes and `Rigor::Type` values; binding them into a
      # scope is `Narrowing`'s.
      module InPatterns
        module_function

        # The class-constant node of a `in C` / `in C => x` pattern (the only `in` shapes whose match is pure
        # `is_a?`), or nil for any pattern that deconstructs, binds, or matches a value.
        def bare_class_node(pattern)
          case pattern
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            pattern
          when Prism::CapturePatternNode
            value = pattern.value
            value if value.is_a?(Prism::ConstantReadNode) || value.is_a?(Prism::ConstantPathNode)
          end
        end

        # The literal nodes of a pattern made of literals alone (`lit`, `lit | lit`, `(lit)`, `lit => x`), or nil.
        def literal_nodes(pattern)
          case pattern
          when Prism::IntegerNode, Prism::StringNode, Prism::SymbolNode,
               Prism::TrueNode, Prism::FalseNode, Prism::NilNode
            [pattern]
          when Prism::ParenthesesNode then literal_nodes(pattern.body)
          when Prism::CapturePatternNode then literal_nodes(pattern.value)
          when Prism::AlternationPatternNode
            left = literal_nodes(pattern.left)
            right = literal_nodes(pattern.right)
            left && right && (left + right)
          end
        end

        # Whether `pattern` holds code of its own — a guard, a pin of anything but a literal or a constant, a lambda, an
        # interpolation or a command literal — that may give the subject another value, through a closure or another
        # object as well as by a write it shows.
        def holds_code?(pattern)
          case pattern
          when Prism::IfNode, Prism::UnlessNode, Prism::PinnedVariableNode, Prism::LambdaNode,
               Prism::EmbeddedStatementsNode, Prism::XStringNode
            true
          when Prism::PinnedExpressionNode then !constant_or_literal?(pattern.expression)
          else pattern.compact_child_nodes.any? { |child| holds_code?(child) }
          end
        end

        def constant_or_literal?(node)
          case node
          when Prism::ConstantReadNode, Prism::ConstantPathNode, Prism::IntegerNode, Prism::FloatNode,
               Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode, Prism::SymbolNode,
               Prism::RegularExpressionNode, Prism::TrueNode, Prism::FalseNode, Prism::NilNode
            true
          else false
          end
        end

        # Notes on every `expr in pat` of an `&&` / `||` chain the variables the chain writes or captures into, by any
        # operand: a literal pattern on one of them narrows nothing ({.chain_written}), since the edges of one operand
        # are laid over the value another one left. The outermost chain is read first, and it covers the inner ones.
        def mark_chain(node)
          return unless node.is_a?(Prism::AndNode) || node.is_a?(Prism::OrNode)

          written = OperandEffects.written_variables(node)
          mark_matches(node, written) unless written.empty?
        end

        def mark_matches(node, written)
          if node.is_a?(Prism::MatchPredicateNode) && !node.frozen?
            node.instance_variable_set(:@rigor_chain_written, chain_written(node) | written)
          end
          node.compact_child_nodes.each { |child| mark_matches(child, written) }
        end

        # The names {.mark_chain} noted on the match `node`.
        def chain_written(node)
          node.instance_variable_get(:@rigor_chain_written) || []
        end

        # `[matched, unmatched]` of `current` under `literal === current` for each of `literals` in turn, or nil where
        # {Complements.literal_test_edges} answers nil.
        def literal_types(current, literals)
          edges = literals.map { |literal| Complements.literal_test_edges(current, literal, :===) }
          return nil if edges.any?(&:nil?)

          unmatched = literals.reduce(current) do |rest, literal|
            Complements.literal_test_edges(rest, literal, :===).last
          end
          [Type::Combinator.union(*edges.map(&:first)), unmatched]
        end

        # Whether the unmatched edge of a literal pattern removes a member of `type`.
        def literal_removes?(pattern, type, scope)
          nodes = literal_nodes(pattern)
          return false if nodes.nil?

          _, unmatched = literal_types(type, nodes.map { |node| scope.type_of(node) })
          !unmatched.nil? && unmatched != type
        end
      end
    end
  end
end
