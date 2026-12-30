# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../operand_effects"
require_relative "case_miss_verdict"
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

        # Whether trying `pattern` against the subject may run code that gives the subject another value, through a
        # closure or another object as well as by a write it shows: a guard, a lambda, an interpolation, a command
        # literal, `self`, a constant that is not a class or module with core's `===`
        # ({CaseMissVerdict.core_case_equality?}), or a pin of a value not known as a literal. A `deconstruct` a
        # program adds to the class of a literal is not looked for.
        def may_run_code?(pattern, scope)
          case pattern
          when Prism::IfNode, Prism::UnlessNode, Prism::LambdaNode, Prism::EmbeddedStatementsNode,
               Prism::EmbeddedVariableNode, Prism::XStringNode, Prism::InterpolatedXStringNode, Prism::SelfNode
            true
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            !CaseMissVerdict.core_case_equality?(pattern, scope)
          when Prism::PinnedVariableNode then !scope.type_of(pattern.variable).is_a?(Type::Constant)
          when Prism::PinnedExpressionNode then !literal_value?(pattern.expression, scope)
          else pattern.compact_child_nodes.any? { |child| may_run_code?(child, scope) }
          end
        end

        # Whether `node` is a literal, or a constant the engine knows as one.
        def literal_value?(node, scope)
          case node
          when Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode,
               Prism::SymbolNode, Prism::RegularExpressionNode, Prism::TrueNode, Prism::FalseNode, Prism::NilNode
            true
          when Prism::ConstantReadNode, Prism::ConstantPathNode then scope.type_of(node).is_a?(Type::Constant)
          else false
          end
        end

        # `outer`, and the variables `node` writes or captures into when it is an `&&` / `||` chain. A literal pattern
        # on one of them narrows nothing anywhere in the chain, whose edges lay one operand's over the value another
        # left.
        def chain_names(node, outer)
          return outer unless node.is_a?(Prism::AndNode) || node.is_a?(Prism::OrNode)

          outer | OperandEffects.written_variables(node)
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
