# frozen_string_literal: true

require "prism"

require_relative "../source/node_walker"
require_relative "captured_locals"
require_relative "global_writer_reach"
require_relative "reflective_ivar_write"

module Rigor
  module Inference
    # The variables a loop body can rebind: what a `while` / `until` rebind fixpoint tracks, what a `for` body joins
    # at its `break`s, and what a `redo` edge iterates ({LoopJumps.redo_entry}).
    module LoopRebinds
      # The instance-variable write forms {.ivar_writes} counts.
      IVAR_WRITE_NODES = Set[
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      NONE = [].freeze
      private_constant :IVAR_WRITE_NODES, :NONE

      module_function

      # Names of locals the loop body can rebind, partitioned into those already bound in `base_scope` (their pre-loop
      # binding seeds the fixpoint) and those FIRST assigned inside the body (no pre-state, so they seed with `nil` for
      # 0-iteration soundness). A loop body introduces no new binding scope — every write leaks to the surrounding scope
      # — so unlike a block there is no introduced-name filter; every local-write form under the body node counts.
      def local_writes(statements, base_scope)
        pre_existing = []
        body_first = []
        Source::NodeWalker.each(statements) do |descendant|
          next unless CapturedLocals::LOCAL_WRITE_NODES.any? { |klass| descendant.is_a?(klass) }

          name = descendant.name
          if base_scope.locals.key?(name)
            pre_existing << name
          else
            body_first << name
          end
        end
        [pre_existing.uniq, body_first.uniq - pre_existing.uniq]
      end

      # Every name a loop's rebind fixpoint tracks, and the body-first locals among them: the locals the body
      # rebinds ({.local_writes}) and the instance variables ({.ivar_writes}).
      def names(statements, base_scope)
        rebound, body_first = local_writes(statements, base_scope)
        [rebound + ivar_writes(statements, base_scope) + body_first, body_first]
      end

      # The variables `entry` binds that the code of a loop body may change before a `redo`: each local, instance
      # variable, global and class variable it writes, and each global a project method may write
      # ({GlobalWriterReach.candidates}).
      def redo_widened(statements, entry)
        names = GlobalWriterReach.candidates(entry).to_a
        Source::NodeWalker.each(statements) do |descendant|
          name = ReflectiveIvarWrite.literal_name(descendant) ||
                 (descendant.name if CapturedLocals::LOCAL_WRITE_NODES.include?(descendant.class) ||
                                     CapturedLocals::NON_LOCAL_WRITE_NODES.include?(descendant.class))
          names << name if name && !CapturedLocals.bound_type(entry, name).nil?
        end
        names.uniq
      end

      # Issue #1930 — the instance variables the loop body can rebind, which the rebind fixpoint widens as it widens a
      # local: a write node (`@n = i + 1`, any depth, a nested block's included) or a literal-name
      # `instance_variable_set` on `self` ({ReflectiveIvarWrite.literal_name}). Only an ivar `base_scope` binds off its
      # ADR-58 declaration seed counts ({CapturedLocals.rebindable_ivar?}), as for a block's write-back: one the method
      # has not bound reads `Dynamic[top]` before the loop, and the join drops it after; one on its declaration seed
      # already holds the union of every write in the class. A call that writes the ivar inside the callee
      # (`self.bump`) is not a write here; the intervening-call reset handles it.
      def ivar_writes(statements, base_scope)
        return NONE if base_scope.ivars.empty?

        names = nil
        Source::NodeWalker.each(statements) do |descendant|
          name = ReflectiveIvarWrite.literal_name(descendant) ||
                 (descendant.name if IVAR_WRITE_NODES.include?(descendant.class))
          next if name.nil? || names&.include?(name) || !CapturedLocals.rebindable_ivar?(base_scope, name)

          (names ||= []) << name
        end
        names || NONE
      end
    end
  end
end
