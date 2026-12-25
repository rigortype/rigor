# frozen_string_literal: true

require "prism"

require_relative "../../type"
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
