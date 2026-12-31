# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "alias_mutation_floor"
require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "unmodelled_use"

module Rigor
  module Inference
    # Issue #4470 — the arguments of a `yield` or `super`, which `StatementEvaluator` threads as it does a call's, and
    # what the code they are handed to may leave in the variables they write.
    module PassedArguments
      LOCAL_WRITES = CapturedLocals::LOCAL_WRITE_NODES
      IVAR_WRITES = Set[
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      GLOBAL_WRITES = Set[
        Prism::GlobalVariableWriteNode, Prism::GlobalVariableOperatorWriteNode, Prism::GlobalVariableOrWriteNode,
        Prism::GlobalVariableAndWriteNode, Prism::GlobalVariableTargetNode
      ].freeze
      CVAR_WRITES = Set[
        Prism::ClassVariableWriteNode, Prism::ClassVariableOperatorWriteNode, Prism::ClassVariableOrWriteNode,
        Prism::ClassVariableAndWriteNode, Prism::ClassVariableTargetNode
      ].freeze
      BODIES = Set[Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
      NO_PARTS = [].freeze
      private_constant :LOCAL_WRITES, :IVAR_WRITES, :GLOBAL_WRITES, :CVAR_WRITES, :BODIES, :NO_PARTS

      module_function

      # What a `yield` or `super` evaluates before it runs, in order: its arguments, then a block-pass. Nothing for
      # any other node.
      def parts(node)
        return NO_PARTS unless node.is_a?(Prism::YieldNode) || node.is_a?(Prism::SuperNode)

        block = node.block if node.is_a?(Prism::SuperNode)
        [node.arguments, (block if block.is_a?(Prism::BlockArgumentNode))].compact
      end

      # `scope` past `node`, a `yield` or `super`, with each variable its arguments write at what the code they are
      # handed to may leave in it. `yield(errors = [])` hands over the Array as `yield(errors)` does, so the local
      # takes the same floor, wherever in the arguments the write stands. That code may also assign an instance
      # variable, a class variable or a global, so one written here is not known afterwards.
      def floor(node, scope)
        parts(node).reduce(scope) { |acc, part| floor_write(part, acc, 0) }
      end

      def floor_write(node, scope, nesting)
        case node
        when *BODIES then return scope
        when Prism::BlockNode, Prism::LambdaNode then nesting += 1
        when *LOCAL_WRITES then scope = floor_written_local(scope, node.name) if node.depth >= nesting
        when *IVAR_WRITES then scope = scope.with_ivar(node.name, unknown)
        when *GLOBAL_WRITES then scope = scope.with_global(node.name, unknown)
        when *CVAR_WRITES then scope = scope.with_cvar(node.name, unknown)
        end
        node.rigor_each_child { |child| scope = floor_write(child, scope, nesting) }
        scope
      end

      # The engine knows what was written and declines to use it, as the mutation floors do.
      def unknown = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

      def floor_written_local(scope, name)
        type = scope.local(name)
        return scope if type.nil? || !AliasMutationFloor.literal_shape?(type)

        floored = AliasMutationFloor.callee_floor(type)
        floored.nil? || floored == type ? scope : UnmodelledUse.floor_handed_local(scope, name, type, floored)
      end
    end
  end
end
