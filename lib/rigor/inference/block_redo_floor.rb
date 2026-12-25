# frozen_string_literal: true

require "prism"

require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "jump_targets"

module Rigor
  module Inference
    # Issue #4139 — the floor for a `redo` in a block or lambda body. A `redo` runs the body again from the scope it
    # leaves, without yielding, and no block pass follows that edge: `x = 0; [1].each { if x == 0; x = 5; redo; end }`
    # folded `x == 0` to true on every pass, so the fall-through was dead and `x` kept `0` after the call.
    #
    # Instead of following the edge, every pass over such a body is entered with `untyped` for each captured binding
    # the body writes or mutates in place, and each reads `untyped` after the call. A `redo` under a nested loop,
    # block or lambda targets that construct ({JumpTargets}) and floors nothing here. A name the block introduces is
    # no capture ({CapturedLocals}) and keeps its binding.
    module BlockRedoFloor
      module_function

      # `scope` floored for `block_node`, or `scope` itself when `block_node` is not a block or lambda body that a
      # `redo` targets. `base_scope` is the call-site scope the body closes over, which decides what is captured.
      def apply(block_node, base_scope, scope)
        return scope unless block_node.is_a?(Prism::BlockNode) || block_node.is_a?(Prism::LambdaNode)
        return scope unless JumpTargets.any?(block_node.body, Prism::RedoNode)

        names = CapturedLocals.writes(block_node, base_scope, non_locals: true) |
                CapturedLocals.content_mutations(block_node, base_scope, non_locals: true).keys
        untyped = DynamicOrigin.untyped(DynamicOrigin::ANALYZER_BUDGET_CUTOFF)
        floored = names.reduce(scope) { |acc, name| CapturedLocals.bind(acc, name, untyped) }
        floored.forget_match_globals.forget_last_line.forget_last_status
      end
    end
  end
end
