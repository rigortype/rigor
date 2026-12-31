# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"

module Rigor
  module Inference
    # Issue #4344 — a capture over a Range, a lambda, a Regexp or a number literal (`1.. => n`) keeps the pattern's own
    # type, which `===` does not make the captured value's. The name takes a `:pattern_value` mark, which changes no
    # type and only withholds reports. {ReportDoubt.rebind} sets it, where a pattern's targets take their marks.
    module ValueCaptureDoubt
      module_function

      # `scope` with a mark on each name `pattern` captures over such a value. `pattern` is a multiple assignment as a
      # whole where one is bound: its right side may hold such a pattern where no evaluation of it marks the name, so
      # the marks are set here, on every name but the ones its targets write.
      def mark(pattern, scope)
        written = written_names(pattern)
        each_capture(pattern) do |capture|
          name = capture.target.name
          next if written.include?(name) || !unequal_value?(capture.value)

          scope = scope.with_report_doubt([:local, name], :pattern_value)
        end
        scope
      end

      # The locals a multiple assignment's targets write; none where `node` is a pattern.
      def written_names(node)
        case node
        when Prism::LocalVariableTargetNode then [node.name]
        when Prism::SplatNode then written_names(node.expression)
        when Prism::MultiWriteNode, Prism::MultiTargetNode
          [*node.lefts, node.rest, *node.rights].flat_map { |target| written_names(target) }
        else []
        end
      end
      private_class_method :written_names

      # Each capture pattern under `node` that writes a local of the scope the walk starts in, or of one outside it. A
      # lambda or a block owns the locals it declares, so a capture of one of those is skipped; a `def` shares none.
      def each_capture(node, nesting = 0, &)
        return if node.is_a?(Prism::DefNode)

        nesting += 1 if node.is_a?(Prism::LambdaNode) || node.is_a?(Prism::BlockNode)
        yield node if node.is_a?(Prism::CapturePatternNode) && node.target.depth >= nesting
        node.rigor_each_child { |child| each_capture(child, nesting, &) }
      end
      private_class_method :each_capture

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
