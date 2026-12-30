# frozen_string_literal: true

require "prism"

require_relative "../source/node_walker"

module Rigor
  module Inference
    # Issue #4344 — a capture over a Range, a lambda, a Regexp or a number literal (`1.. => n`) keeps the pattern's own
    # type, which `===` does not make the captured value's. The name takes a `:pattern_value` mark, which changes no
    # type and only withholds reports. {ReportDoubt.rebind} sets it, where a pattern's targets take their marks.
    module ValueCaptureDoubt
      module_function

      # `scope` with a mark on each name `pattern` captures over such a value.
      def mark(pattern, scope)
        Source::NodeWalker.each(pattern) do |node|
          next unless node.is_a?(Prism::CapturePatternNode) && unequal_value?(node.value)

          scope = scope.with_report_doubt([:local, node.target.name], :pattern_value)
        end
        scope
      end

      def unequal_value?(node)
        case node
        when Prism::RangeNode, Prism::LambdaNode, Prism::RegularExpressionNode,
             Prism::InterpolatedRegularExpressionNode, Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode,
             Prism::ImaginaryNode
          true
        when Prism::AlternationPatternNode
          unequal_value?(node.left) || unequal_value?(node.right)
        when Prism::ParenthesesNode, Prism::StatementsNode
          node.compact_child_nodes.any? { |child| unequal_value?(child) }
        else
          false
        end
      end
      private_class_method :unequal_value?
    end
  end
end
