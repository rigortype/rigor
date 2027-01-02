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
    # written ({.after_all}: `(@rows ||= build).each { … }`), and no variable gains a type the callees do not show
    # ({.unshown}, {.bounded}).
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
      # Every node that assigns an instance variable.
      WRITES = (VALUE_WRITES | [Prism::InstanceVariableTargetNode]).freeze
      # Bodies that do not run where they are written, or run on another `self`.
      NON_RUNNING_NODES = Set[
        Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode, Prism::LambdaNode
      ].freeze
      # The most `def` bodies one {.shown_writes} follows.
      DEF_BUDGET = 8
      private_constant :VALUE_WRITES, :SKIPPING_NODES, :IDENTITY_NAMES, :WRITES, :NON_RUNNING_NODES, :DEF_BUDGET

      module_function

      # Whether `call`, a candidate call ({InterveningIvarReset.candidate?}), is one of {IDENTITY_NAMES} on `self`,
      # which the project does not define on `self`'s class. A call in its arguments is a candidate of its own.
      def identity_call?(call, scope)
        return false unless self_call?(call) && IDENTITY_NAMES.include?(call.name)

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

      # The names the reset past `calls` leaves alone, as a `Set`: those it would widen although nothing shows `calls`
      # to have written them ({.shown_writes}). The type a method returns carries no mark, so a type added here reaches
      # its callers as a fact: `@io = StringIO.new; @io.puts(header); @io` would answer every class `@io` ever holds.
      # A variable bound to `nil` itself is not one of them: it is what #4501 reported on correct programs.
      def unshown(scope, calls)
        seed = scope.class_ivars_for(scope.self_type.class_name)
        names = seed.keys.select { |name| widens?(scope.ivar(name), seed[name]) }
        return Set.new if names.empty?

        shown = shown_writes(scope, calls)
        shown == :all ? Set.new : names.to_set - shown
      end

      def widens?(bound, seed_type)
        return false if bound.nil? || bound == Type::Combinator.constant_of(nil)

        Type::Combinator.union(bound, seed_type) != bound
      end
      private_class_method :widens?

      # `widened`, the scope the reset made of `before`, with the optimistic mark on each variable it bounds: a bet no
      # truthiness test may read as proof. One in `unshown` keeps its binding as it is. One that had ruled `nil` out
      # and was widened loses the `nil` again, and the declaration mark with it, which would hide a `nil` the program
      # writes later (`[yield].each { @x = nil }`).
      def bounded(before, widened, unshown)
        widened.ivars.reduce(widened) do |acc, (name, type)|
          bound = before.ivar(name)
          next mark(acc, before, name) if unshown.include?(name)
          next acc if bound.nil? || type.equal?(bound) || type == bound || !nil_free?(bound)

          mark(rebind(acc, before, name, Narrowing.narrow_non_nil(type)), before, name)
        end
      end

      # The names the callees of `calls` are seen to assign any value, in their own bodies or in a self-call's they
      # make; `:all` where the reset already knows no better or is exact, since one of `calls` runs code the program
      # does not show, or the effects of all of them are proven.
      def shown_writes(scope, calls)
        return :all unless calls.all? { |call| self_call?(call) }
        return :all if InterveningIvarReset.proven_effects(calls, scope)
        return Set.new unless scope.self_type.is_a?(Type::Nominal)

        calls.each_with_object(Set.new) { |call, names| read_callee(call, scope, names, {}.compare_by_identity) }
      end
      private_class_method :shown_writes

      def read_callee(call, scope, names, visited)
        def_node = DirectIvarWrites.callee_def(call, scope.self_type.class_name.to_s, scope)
        return if def_node.nil? || visited.key?(def_node) || visited.size >= DEF_BUDGET

        visited[def_node] = true
        read_writes(def_node, scope, names, visited)
      end
      private_class_method :read_callee

      def read_writes(node, scope, names, visited)
        names << node.name if WRITES.include?(node.class)
        read_callee(node, scope, names, visited) if self_call?(node)
        node.rigor_each_child do |child|
          read_writes(child, scope, names, visited) unless NON_RUNNING_NODES.include?(child.class)
        end
      end
      private_class_method :read_writes

      def self_call?(call) = call.is_a?(Prism::CallNode) && InterveningIvarReset.self_call?(call)
      private_class_method :self_call?

      def rebind(scope, before, name, type)
        bound = scope.with_ivar(name, type)
        before.declaration_sourced?(:ivar, name) ? bound.seed_declaration_sourced_ivar(name, type) : bound
      end
      private_class_method :rebind

      def mark(scope, before, name)
        cause = OptimisticOrigin.stronger_cause(before.optimistic_ivar(name), OptimisticOrigin::DERIVED)
        scope.with_optimistic_ivar(name, cause, miss: nil)
      end
      private_class_method :mark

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
