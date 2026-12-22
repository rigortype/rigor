# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../typing_state"
require_relative "body_fixpoint"
require_relative "captured_locals"
require_relative "jump_targets"

module Rigor
  module Inference
    # The jumps that target a loop body ({JumpTargets}): its `next`s, its `break`s and its `redo`s, each an
    # identity-keyed Hash used as a membership set, or nil when the body has none. The sinks also collect jumps that
    # belong to a construct evaluated under the loop's collection without installing its own (a `->` body), and the
    # consumers filter against these sets.
    LoopJumps = Data.define(:nexts, :breaks, :redoes)

    class LoopJumps
      NONE = new(nexts: nil, breaks: nil, redoes: nil).freeze

      # In {JumpTargets.kinds}' bit order: `next` 0b001, `break` 0b010, `redo` 0b100.
      CLASSES = [Prism::NextNode, Prism::BreakNode, Prism::RedoNode].freeze
      private_constant :CLASSES

      # Installed around the passes over a body a `redo` targets, so that such a loop inside one bounds its own edge
      # ({StatementEvaluator#redo_widened_entry}).
      IN_REDO_LOOP = TypingState.frame(
        :in_redo_loop, reason: "a flag installed around the passes over a body a `redo` targets",
                       witness: "spec/fixtures/typing_state_witnesses/redo_loop.rb"
      )

      # A body with no targeting jump pays one allocation-free scan.
      def self.of(statements)
        kinds = JumpTargets.kinds(statements, CLASSES)
        return NONE if kinds.zero?

        nexts = JumpTargets.of(statements, Prism::NextNode) if kinds.anybits?(0b001)
        breaks = JumpTargets.of(statements, Prism::BreakNode) if kinds.anybits?(0b010)
        redoes = JumpTargets.of(statements, Prism::RedoNode) if kinds.anybits?(0b100)
        new(nexts: nexts, breaks: breaks, redoes: redoes)
      end

      # Issue #4089 — a loop body's entry with the back edge each `redo` takes, which runs the body again without
      # testing the predicate: `entry` joined with the scope at every `redo`, to a fixpoint. The edge stays inside one
      # iteration, so it widens what the pass enters with and nothing else: a `redo` state reaches the continuation
      # only through a pass that runs on from it.
      #
      # The block evaluates the body once from a scope and returns the scopes at its `redo`s. Only `names`, the
      # pre-bound locals and instance variables the body writes, are iterated, as the loop's own rebinds are
      # ({BodyFixpoint}); a global, class variable or content mutation takes the one join of the last pass's scopes
      # (issue #1464). A local the body binds first is unbound at entry and the join leaves it so, which reads
      # `Dynamic[top]`: Ruby has `nil` there on the first pass and the `redo` path's value on a repeated one.
      def self.redo_entry(entry, names, &)
        scopes, bindings = redo_fixpoint(entry, names, &)
        joined = scopes.reduce(entry) { |acc, scope| acc.join(scope) }
        bindings.reduce(joined) { |acc, (name, type)| CapturedLocals.bind(acc, name, type) }
      end

      # `[scopes, bindings]`: the `redo` scopes of the last pass, and each name's converged entry binding.
      def self.redo_fixpoint(entry, names)
        return [yield(entry), {}] if names.empty?

        scopes = []
        bindings = BodyFixpoint.converge(
          names: names,
          seed_bindings: names.to_h { |name| [name, CapturedLocals.bound_type(entry, name)] },
          widen: Type::Combinator.method(:widen_value_pinned),
          evaluate_body: lambda do |assumed|
            scopes = yield(assumed.reduce(entry) { |acc, (name, type)| CapturedLocals.bind(acc, name, type) })
            names.filter_map do |name|
              types = scopes.filter_map { |scope| CapturedLocals.bound_type(scope, name) }
              [name, Type::Combinator.union(*types)] unless types.empty?
            end.to_h
          end
        )
        [scopes, bindings]
      end
      private_class_method :redo_fixpoint
    end
  end
end
