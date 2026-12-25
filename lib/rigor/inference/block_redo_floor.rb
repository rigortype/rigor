# frozen_string_literal: true

require "prism"

require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "jump_targets"
require_relative "match_rebinding"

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
      # `foreign_self` says the block runs on an object provably not `self` (issue #1402), so no instance variable is
      # the caller's to floor. The match globals are forgotten only when the body may run a match; the full reading
      # counts, since a later run a `redo` starts may reach any of them.
      def apply(block_node, base_scope, scope, foreign_self: false)
        return scope unless block_node.is_a?(Prism::BlockNode) || block_node.is_a?(Prism::LambdaNode)
        return scope unless JumpTargets.any?(block_node.body, Prism::RedoNode)

        untyped = DynamicOrigin.untyped(DynamicOrigin::ANALYZER_BUDGET_CUTOFF)
        floored = captured_names(block_node, base_scope, foreign_self).reduce(scope) do |acc, name|
          CapturedLocals.bind(acc, name, untyped)
        end
        floored = floored.forget_match_globals if MatchRebinding.may_match?(block_node.body, scope)
        floored.forget_last_line.forget_last_status
      end

      def captured_names(block_node, base_scope, foreign_self)
        names = CapturedLocals.writes(block_node, base_scope, non_locals: true, foreign_self: foreign_self) |
                CapturedLocals.content_mutations(block_node, base_scope, non_locals: true).keys
        foreign_self ? names.reject { |name| CapturedLocals.ivar_name?(name) } : names
      end
      private_class_method :captured_names
    end
  end
end
