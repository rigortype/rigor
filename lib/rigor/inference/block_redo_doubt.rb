# frozen_string_literal: true

require "prism"

require_relative "captured_locals"
require_relative "jump_targets"

module Rigor
  module Inference
    # Issue #4139 — the doubt a `redo` in a block or lambda body casts. A `redo` runs the body again from the scope it
    # leaves, without yielding, and no block pass follows that edge: `x = 0; [1].each { if x == 0; x = 5; redo; end }`
    # folds `x == 0` to true on every pass, so the fall-through is dead and `x` keeps `0` after the call.
    #
    # The edge is not followed and no type changes. Each captured local or instance variable the body writes or mutates
    # in place takes a `:redo` mark ({ReportDoubt}) at the entry of every pass and after the call, which only withholds
    # a report.
    #
    # A `redo` under a nested loop, block or lambda targets that construct ({JumpTargets}) and marks nothing here. A
    # name the block introduces is no capture ({CapturedLocals}). A global or class variable takes no mark.
    module BlockRedoDoubt
      module_function

      # `scope` marked for `block_node`, or `scope` itself when `block_node` is not a block or lambda body that a
      # `redo` targets. `base_scope` is the call-site scope the body closes over, which decides what is captured.
      # `foreign` says the block runs on an object provably not `self` (issue #1402), so no instance variable is the
      # caller's to mark.
      def apply(block_node, base_scope, scope, foreign: false)
        return scope unless targeted?(block_node)

        captured_names(block_node, base_scope, foreign).reduce(scope) do |acc, name|
          next acc if name.start_with?("$", "@@")

          acc.with_report_doubt([CapturedLocals.variable_kind(name), name], :redo)
        end
      end

      def targeted?(block_node)
        return false unless block_node.is_a?(Prism::BlockNode) || block_node.is_a?(Prism::LambdaNode)

        JumpTargets.any?(block_node.body, Prism::RedoNode)
      end

      def captured_names(block_node, base_scope, foreign)
        names = CapturedLocals.writes(block_node, base_scope, non_locals: true) |
                CapturedLocals.content_mutations(block_node, base_scope, non_locals: true).keys
        foreign ? names.reject { |name| CapturedLocals.ivar_name?(name) } : names
      end
      private_class_method :targeted?, :captured_names
    end
  end
end
