# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "captured_locals"
require_relative "dynamic_origin"

module Rigor
  module Inference
    # Issue #3107 — the indexed-slot half of the B2.1 retry widening ({StatementEvaluator#widen_entry_for_retry}). An
    # indexed-slot narrowing (`h[:k]`, `a[0]`) the entry holds re-enters the body joined with the slot's narrowing on
    # every scope of the edge, as a local's binding does: `h[:k] ||= 0` before a body that runs `h[:k] += 1`
    # re-enters with `Integer`. A narrowing only the edge holds is not carried: the entry then reads the receiver's
    # element type, which covers it.
    #
    # A scope that holds no narrowing for the slot never sends it back to the receiver's declared element type, which
    # can add a `nil` no pass reads (`Hash[Symbol, Integer?]` after `h[:k] ||= 0`). A `retry` scope holds none
    # whenever the raise sources feeding the rescue clause disagree on the slot (`Scope#at_raise_edge` keeps only a
    # fact every source holds); when no retrying arm names a local receiver, the scope is skipped and the slot's state
    # is left to the raise scopes absorbed on the same edge. Those are the statement post-scopes of the body's frame:
    # they carry a statement-level write, but not yet one inside an operand the evaluator only types (`return
    # (h[:k] = :bad; flaky)`, an attribute operator write), which the rescue entry's raise sources do see, so such a
    # slot keeps the entry's narrowing (#4097). Otherwise (a body or clause write that drops the narrowing, a rebound
    # receiver, an instance-variable receiver a call in the clause may write) the slot joins `Dynamic[top]`, which
    # reports nothing.
    module RetrySlotWidening
      # The gradual member a retried slot joins when a scope on the edge holds no narrowing for it.
      UNKNOWN_SLOT = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

      # The nodes that name a local.
      MENTION_NODES = Set[*CapturedLocals::LOCAL_WRITE_NODES, Prism::LocalVariableReadNode].freeze
      private_constant :MENTION_NODES

      module_function

      # `scope_acc` with each slot the entry of `widening` narrows, and `scope_acc` still does, widened by
      # `post_scope`'s narrowing of the slot. `from_raise` says `post_scope` is a raise scope of the primary body
      # rather than a `retry` scope. The block answers the widened type for `(key, pre, current, post)`, or nil to
      # leave the slot as it is.
      def absorb(scope_acc, post_scope, widening, from_raise)
        entry_table = widening.entry.indexed_narrowings
        return scope_acc if entry_table.empty?

        arms = from_raise ? nil : widening.edge.retrying_arms
        post_table = post_scope.indexed_narrowings
        entry_table.each do |key, pre|
          current = scope_acc.indexed_narrowings[key]
          next if current.nil?

          post = post_table[key]
          if IndexedNarrowing::SlotWrite.filled?(key.receiver_kind)
            scope_acc = absorb_filled(scope_acc, post, arms, key)
            next
          end

          if post.nil?
            next if arms && !arms_may_move?(arms, key)

            post = UNKNOWN_SLOT
          end
          widened = yield(key, pre, current, post)
          next unless widened

          scope_acc = scope_acc.with_indexed_narrowing(key.receiver_kind, key.receiver_name, key.key, widened)
        end
        scope_acc
      end

      # A filled entry (issue #4151) has no type to widen: a retried path that may have moved the slot without it
      # drops it.
      def absorb_filled(scope_acc, post, arms, key)
        return scope_acc unless post.nil? && (arms.nil? || arms_may_move?(arms, key))

        scope_acc.without_indexed_narrowing(key.receiver_kind, key.receiver_name, key.key)
      end

      # Whether a retrying arm may have moved the slot `key`: its receiver is an instance variable (a call in the arm
      # may write it), or a local some node of an arm names.
      def arms_may_move?(arms, key)
        return true unless IndexedNarrowing::SlotWrite.receiver_kind(key.receiver_kind) == :local

        arms.any? { |arm| names?(arm, key.receiver_name) }
      end

      def names?(node, name)
        return true if MENTION_NODES.include?(node.class) && node.name == name

        node.rigor_each_child { |child| return true if names?(child, name) }
        false
      end
    end
  end
end
