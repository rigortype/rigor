# frozen_string_literal: true

require "prism"

require_relative "captured_locals"
require_relative "jump_targets"
require_relative "operand_effects"

module Rigor
  module Inference
    # The doubt cast by a write that no pass follows: each captured local or instance variable such code writes takes a
    # report mark ({ReportDoubt}), which only withholds a report. No type changes.
    #
    # Issue #4139 — a `redo` in a block or lambda body runs the body again from the scope it leaves, without yielding,
    # and no block pass follows that edge: `x = 0; [1].each { if x == 0; x = 5; redo; end }` folds `x == 0` to true on
    # every pass, so the fall-through is dead and `x` keeps `0` after the call. The mark (`:redo`) is made at the entry
    # of every pass and after the call. A `redo` under a nested loop, block or lambda targets that construct
    # ({JumpTargets}) and marks nothing here.
    #
    # Issue #4362 — a `super` block's body is not entered, and a lambda literal's parameter default runs at a call of
    # the lambda (`:unfollowed`).
    #
    # A name the block introduces is no capture ({CapturedLocals}). A global or class variable takes no mark.
    module BlockRedoDoubt
      module_function

      # `scope` marked for `block_node`, or `scope` itself when `block_node` is not a block or lambda body that a
      # `redo` targets. `base_scope` is the call-site scope the body closes over, which decides what is captured.
      # `foreign` says the block runs on an object provably not `self` (issue #1402), so no instance variable is the
      # caller's to mark.
      def apply(block_node, base_scope, scope, foreign: false)
        return scope unless targeted?(block_node)

        mark(block_node, base_scope, scope, :redo, foreign: foreign)
      end

      # Issue #4362 — `super`'s block, which no pass follows: the yielding method is not known.
      def super_block(node, base_scope, scope)
        return scope unless node.is_a?(Prism::SuperNode) || node.is_a?(Prism::ForwardingSuperNode)

        block = node.block
        return scope unless block.is_a?(Prism::BlockNode)

        mark(block, base_scope, scope, :unfollowed)
      end

      # Issue #4362 — a lambda parameter default runs at a call of the lambda, which no pass follows.
      def parameter_defaults(lambda_node, base_scope, scope)
        params = lambda_node.parameters
        # The gate only spares the walks below a list whose defaults can write nothing.
        return scope unless params && OperandEffects.any?(params)

        mark(lambda_node, base_scope, scope, :unfollowed, body: params)
      end

      def mark(node, base_scope, scope, reason, foreign: false, body: node.body)
        captured_names(node, base_scope, foreign, body).reduce(scope) do |acc, name|
          next acc if name.start_with?("$", "@@")

          acc.with_report_doubt([CapturedLocals.variable_kind(name), name], reason)
        end
      end

      def targeted?(block_node)
        return false unless block_node.is_a?(Prism::BlockNode) || block_node.is_a?(Prism::LambdaNode)

        JumpTargets.any?(block_node.body, Prism::RedoNode)
      end

      def captured_names(block_node, base_scope, foreign, body)
        names = CapturedLocals.writes(block_node, base_scope, non_locals: true, body: body)
        names |= CapturedLocals.content_mutations(block_node, base_scope, non_locals: true, body: body).keys
        foreign ? names.reject { |name| CapturedLocals.ivar_name?(name) } : names
      end
      private_class_method :targeted?, :captured_names, :mark
    end
  end
end
