# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "direct_ivar_writes"
require_relative "optimistic_origin"
require_relative "project_method_ownership"

module Rigor
  module Inference
    # Issue #4501 — what bounds the reset past the self-calls in a statement call's operands
    # ({InterveningIvarReset.after_operands}): a variable the operands write after those calls ran keeps the value
    # written ({.after_all}: `(@rows ||= build).each { … }`), and no variable gains a `nil` the callees do not show
    # ({.without_unseen_nil}).
    module OperandIvarRewrites
      # The writes of one instance variable that run their value first.
      VALUE_WRITES = Set[
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode,
        Prism::InstanceVariableOperatorWriteNode
      ].freeze
      # Code that may go on with a write in it not run: it rescues an exception the value raised, or the value jumps
      # out of it (`[1].map { @x = reset ? 1 : next }`). A block may also run on another `self`.
      SKIPPING_NODES = Set[
        Prism::RescueModifierNode, Prism::BeginNode, Prism::BlockNode, Prism::WhileNode, Prism::UntilNode,
        Prism::ForNode
      ].freeze
      # The `Kernel` methods that ask `self` what it is and run no other code. {SelfCallIvarWrites} proves them only for
      # a class whose ancestors it can all read, and `self.class` is too common an operand to give up every binding
      # for.
      IDENTITY_NAMES = Set[
        :class, :nil?, :frozen?, :object_id, :is_a?, :kind_of?, :instance_of?, :__method__, :block_given?
      ].freeze
      private_constant :VALUE_WRITES, :SKIPPING_NODES, :IDENTITY_NAMES

      module_function

      # Whether `call`, a candidate call ({InterveningIvarReset.candidate?}), is one of {IDENTITY_NAMES} on `self`,
      # which the project does not define on `self`'s class. A call in its arguments is a candidate of its own.
      def identity_call?(call, scope)
        return false unless call.is_a?(Prism::CallNode) && IDENTITY_NAMES.include?(call.name)
        return false unless InterveningIvarReset.self_call?(call)

        self_type = scope.self_type
        kind = self_type.is_a?(Type::Singleton) ? :singleton : :instance
        !ProjectMethodOwnership.defines?(self_type.class_name, call.name, kind, scope)
      end

      # The names each of `calls` sits in the value written to, as a `Set`. A call found in no operand, or a write
      # in one of {SKIPPING_NODES} in the operands, names nothing.
      def after_all(operands, calls)
        names = {}.compare_by_identity
        calls.each { |call| names[call] = Set.new }
        operands.each { |operand| collect(operand, Set.new, false, names) }
        names.each_value.reduce(:&)
      end

      # `widened`, the scope the reset made of `before`, less each `nil` it added to a binding that had ruled it out,
      # unless one of `calls` visibly assigns the variable `nil` ({DirectIvarWrites}). The type a method returns
      # carries no declaration mark, so `@rows = []; @rows.concat(read_rows); @rows` would hand its callers a possible
      # `nil`. The binding takes the optimistic mark instead: its nil-freeness is a bet, so no truthiness test on it
      # is read as proof.
      def without_unseen_nil(before, widened, calls)
        nil_writes = nil
        widened.ivars.reduce(widened) do |acc, (name, type)|
          bound = before.ivar(name)
          next acc if bound.nil? || type.equal?(bound) || nil_free?(type) || !nil_free?(bound)

          nil_writes ||= calls.map { |call| DirectIvarWrites.of(call, before) }.reduce(:|)
          nil_writes.include?(name) ? acc : rebind_nil_free(acc, before, name, Narrowing.narrow_non_nil(type))
        end
      end

      def rebind_nil_free(scope, before, name, type)
        cause = OptimisticOrigin.stronger_cause(before.optimistic_ivar(name), OptimisticOrigin::DERIVED)
        bound = scope.with_ivar(name, type)
        bound = bound.seed_declaration_sourced_ivar(name, type) if before.declaration_sourced?(:ivar, name)
        bound.with_optimistic_ivar(name, cause, miss: nil)
      end
      private_class_method :rebind_nil_free

      def nil_free?(type) = Narrowing.narrow_non_nil(type) == type
      private_class_method :nil_free?

      def collect(node, written, skipped, names)
        names[node] = written if names.key?(node)
        skipped ||= SKIPPING_NODES.include?(node.class)
        written |= [node.name] if !skipped && VALUE_WRITES.include?(node.class)
        node.rigor_each_child { |child| collect(child, written, skipped, names) }
      end
      private_class_method :collect
    end
  end
end
