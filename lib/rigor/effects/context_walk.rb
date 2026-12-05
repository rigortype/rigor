# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "definition_context"

module Rigor
  module Effects
    # #409 — {Scanner}'s traversal: DFS pre-order over an explicit stack, so no file is nested too deeply to scan,
    # carrying the {DefinitionContext} a `self`-rebinding node moves. The walk descends into a node only when the block
    # answers {DESCEND}, so a block can hand back whatever a handler returned to stop there. With effects on by
    # default every file reaches the scan, and the recursive walk this replaces ran out of Ruby stack on a long
    # `if` / `elsif` chain before the per-file containment could see it.
    module ContextWalk
      DESCEND = Object.new.freeze

      module_function

      def each(root, context)
        stack = [[root, context]]
        until stack.empty?
          node, node_context = stack.pop
          next unless node.is_a?(Prism::Node) && yield(node, node_context).equal?(DESCEND)

          push_children(stack, node, node_context)
        end
      end

      # Pushed in reverse, so the children pop in source order.
      def push_children(stack, node, context)
        rebinds = DefinitionContext.rebinds?(node)
        children = []
        node.rigor_each_child { |child| children << [child, rebinds ? context.for_child(node, child) : context] }
        stack.concat(children.reverse)
      end
    end
  end
end
