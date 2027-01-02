# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "direct_ivar_writes"
require_relative "dynamic_origin"
require_relative "intervening_ivar_reset"

module Rigor
  module Inference
    # Issue #4501 — an instance variable bound to `nil` past the self-calls in a statement call's receiver and
    # arguments (`$stdout.puts(reset)`, `[reset].size`). One such a call is proven ({SelfCallIvarWrites}) or seen
    # ({.seen_writes}) to assign becomes untyped.
    #
    # It does not take its class-ivar seed, as past a bare `reset` ({InterveningIvarReset.widen}): the seed names
    # every type the class ever stores there, and a declared return type then disagrees with the ones `reset` does not
    # store (#2471). Any other variable keeps its binding, since a `nil` is what the false reports came from, and a
    # call that merely may write one is no evidence that it did.
    module OperandIvarRewrites
      # The nodes that assign one instance variable.
      WRITES = Set[
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode,
        Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      # Code in a callee that runs later or on another `self`.
      NON_RUNNING_NODES = Set[*InterveningIvarReset::NON_RUNNING_NODES, Prism::LambdaNode].freeze
      private_constant :WRITES, :NON_RUNNING_NODES

      module_function

      # `scope` past `call_node`, a statement call. {.before_block} did it for one with a literal block, which may have
      # written the variable since.
      def after_operands(call_node, scope)
        call_node.block.is_a?(Prism::BlockNode) ? scope : forget_nils(call_node, scope)
      end

      # `scope` as the operands of `call_node` leave it to its literal block.
      def before_block(call_node, scope) = forget_nils(call_node, scope)

      def forget_nils(call_node, scope)
        nil_type = Type::Combinator.constant_of(nil)
        names = scope.ivars.filter_map { |name, type| name if type == nil_type }
        return scope if names.empty?

        calls = self_calls(call_node, scope)
        return scope if calls.empty?

        written = written_names(calls, scope)
        names.select { |name| written.include?(name) }.reduce(scope) do |acc, name|
          acc.with_ivar(name, DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR))
        end
      end
      private_class_method :forget_nils

      # The implicit-self and `self.` calls in the operands that run on `self` where they are written.
      def self_calls(call_node, scope)
        [call_node.receiver, call_node.arguments].compact.flat_map do |operand|
          InterveningIvarReset.candidate_calls(operand, false, scope).select { |call| self_call?(call) }
        end
      end
      private_class_method :self_calls

      # The names `calls` are proven to assign, or are seen to where there is no proof. One that is only seen to take
      # a literal `nil` is left out: it reads `nil` still.
      def written_names(calls, scope)
        seen = {}
        visited = {}.compare_by_identity
        calls.each { |call| read_callee(call, scope, seen, visited) }
        proven = InterveningIvarReset.proven_writes(calls, scope)
        proven ? proven.reject { |name| seen[name] == false }.to_set : seen.select { |_, value| value }.keys.to_set
      end
      private_class_method :written_names

      # Adds to `seen` the names the callee of `call` assigns, in its own body or in a self-call's it makes: true for
      # one that takes a value, false for one that takes only a literal `nil`.
      def read_callee(call, scope, seen, visited)
        def_node = callee_def(call, scope)
        return if def_node.nil? || visited.key?(def_node) || visited.size >= SelfCallIvarWrites::DEF_BUDGET

        visited[def_node] = true
        read_writes(def_node, scope, seen, visited)
      end
      private_class_method :read_callee

      def callee_def(call, scope)
        case scope.self_type
        when Type::Nominal then DirectIvarWrites.callee_def(call, scope.self_type.class_name, scope)
        when Type::Singleton then scope.singleton_def_for(scope.self_type.class_name, call.name)
        end
      end
      private_class_method :callee_def

      def read_writes(node, scope, seen, visited)
        seen[node.name] ||= !nil_write?(node) if WRITES.include?(node.class)
        read_callee(node, scope, seen, visited) if self_call?(node)
        node.rigor_each_child do |child|
          read_writes(child, scope, seen, visited) unless NON_RUNNING_NODES.include?(child.class)
        end
      end
      private_class_method :read_writes

      def nil_write?(node) = !node.is_a?(Prism::InstanceVariableTargetNode) && node.value.is_a?(Prism::NilNode)
      private_class_method :nil_write?

      def self_call?(node) = node.is_a?(Prism::CallNode) && InterveningIvarReset.self_call?(node)
      private_class_method :self_call?
    end
  end
end
