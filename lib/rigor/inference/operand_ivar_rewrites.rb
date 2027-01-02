# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "direct_ivar_writes"
require_relative "intervening_ivar_reset"
require_relative "optimistic_origin"
require_relative "project_method_ownership"

module Rigor
  module Inference
    # Issue #4501 — the reset of {InterveningIvarReset} past the calls in a statement call's operands
    # ({.after_operands}), and what bounds it past self-calls: a variable the operands write after those calls ran
    # keeps the value written ({.after_all}: `(@rows ||= build).each { … }`), and no variable gains a type the callees
    # do not show ({.unshown}, {.bounded}).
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
      private_constant :VALUE_WRITES, :SKIPPING_NODES, :IDENTITY_NAMES, :WRITES, :NON_RUNNING_NODES

      module_function

      # `scope` past the calls in a statement call's receiver and arguments, none of which reset anything by itself:
      # issue #1402 — a `yield`, a `super` or a proc's call (`@items << yield`, `log(blk.call)`, `items.each(&blk)`)
      # widens every narrowed name; issue #4501 — an implicit-self or `self.` call (`$stdout.puts(reset)`,
      # `[reset].size`) widens the names it may write. Both widen as {InterveningIvarReset.after_operand} does past a
      # condition's calls, but for what self-calls alone are not seen to write ({.unshown}). Past a call with a literal
      # block only the unknown code widens again: {.before_block} did the rest, and the block may have written since.
      def after_operands(call_node, scope) = reset_operands(call_node, scope, entry: false)

      # `scope` as the operands leave it to `call_node`'s literal block. No binding takes the declaration mark there,
      # which would hide a `nil` the block writes.
      def before_block(call_node, scope) = reset_operands(call_node, scope, entry: true)

      def reset_operands(call_node, scope, entry:)
        return scope unless InterveningIvarReset.narrowed_ivars?(scope)

        block = call_node.block
        operands = [call_node.receiver, call_node.arguments, (block if block.is_a?(Prism::BlockArgumentNode))].compact
        calls = operand_calls(operands, scope)
        unknown = !calls.all? { |call| self_call?(call) }
        return scope if calls.empty? || (!entry && !unknown && block.is_a?(Prism::BlockNode))

        kept = after_all(operands, calls)
        left = unshown(scope, calls) - kept
        widened = InterveningIvarReset.widen_past(calls, scope, kept: kept | left)
        unknown && !entry ? widened : bounded(scope, widened, left)
      end

      # The candidate calls in `operands`, with a `&blk` that forwards a local block, which the call runs.
      def operand_calls(operands, scope)
        forwarded = operands.grep(Prism::BlockArgumentNode)
                            .select { |block| block.expression.is_a?(Prism::LocalVariableReadNode) }
        operands.flat_map { |operand| InterveningIvarReset.candidate_calls(operand, false, scope) }
                .reject { |call| identity_call?(call, scope) } + forwarded
      end
      private_class_method :reset_operands, :operand_calls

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
      # to have written them ({.seen_writes}). The type a method returns carries no mark, so a type added here reaches
      # its callers as a fact: `@io = StringIO.new; @io.puts(header); @io` would answer every class `@io` ever holds.
      # A variable bound to `nil` itself is not one of them: it is what #4501 reported on correct programs.
      def unshown(scope, calls)
        seed = scope.class_ivars_for(scope.self_type.class_name)
        names = seed.keys.select { |name| widens?(scope.ivar(name), seed[name]) }.to_set
        # A `yield`, a `super` or a proc's call runs code the program does not show.
        return Set.new if names.empty? || !calls.all? { |call| self_call?(call) }

        effects = InterveningIvarReset.proven_effects(calls, scope)
        names &= effects.written if effects
        return names if names.empty?

        seen = seen_writes(scope, calls)
        # A proof reads methods {.seen_writes} may not resolve to, so only an idle `||=` takes a name out of it.
        effects ? names.select { |name| seen[name] == false }.to_set : names.reject { |name| seen[name] }.to_set
      end

      def widens?(bound, seed_type)
        return false if bound.nil? || bound == Type::Combinator.constant_of(nil)

        Type::Combinator.union(bound, seed_type) != bound
      end
      private_class_method :widens?

      # `widened`, the scope the reset made of `before`, with a mark on each variable it bounds that no condition on it
      # is reported through, and that nothing which types the program sees ({OptimisticOrigin::REPORT_ONLY}). One in
      # `unshown` keeps its binding as it is. One that had ruled `nil` out and was widened loses the `nil` again, and
      # the declaration mark with it, which would hide a `nil` the program writes later (`[yield].each { @x = nil }`).
      def bounded(before, widened, unshown)
        widened.ivars.reduce(widened) do |acc, (name, type)|
          bound = before.ivar(name)
          next mark(acc, before, name) if unshown.include?(name)
          next acc if bound.nil? || type.equal?(bound) || type == bound || !nil_free?(bound)

          mark(acc.with_ivar(name, Narrowing.narrow_non_nil(type)), before, name)
        end
      end

      # A mark the binding already carried stays as it was.
      def mark(scope, before, name)
        cause = before.optimistic_ivar(name)
        return scope.with_optimistic_ivar(name, OptimisticOrigin::REPORT_ONLY) if cause.nil?

        scope.with_optimistic_ivar(name, cause, miss: before.optimistic_ivar_miss(name))
      end
      private_class_method :mark

      # The names the callees of `calls` are seen to assign any value, in their own bodies or in a self-call's they
      # make: true for one assigned, false for one only an `||=` names that assigns nothing ({.held?}).
      def seen_writes(scope, calls)
        return {} unless scope.self_type.is_a?(Type::Nominal)

        calls.each_with_object({}) { |call, names| read_callee(call, scope, names, {}.compare_by_identity) }
      end
      private_class_method :seen_writes

      def read_callee(call, scope, names, visited)
        def_node = DirectIvarWrites.callee_def(call, scope.self_type.class_name.to_s, scope)
        return if def_node.nil? || visited.key?(def_node) || visited.size >= SelfCallIvarWrites::DEF_BUDGET

        visited[def_node] = true
        read_writes(def_node, scope, names, visited)
      end
      private_class_method :read_callee

      def read_writes(node, scope, names, visited)
        names[node.name] ||= !held?(node, scope) if WRITES.include?(node.class)
        read_callee(node, scope, names, visited) if self_call?(node)
        node.rigor_each_child do |child|
          read_writes(child, scope, names, visited) unless NON_RUNNING_NODES.include?(child.class)
        end
      end
      private_class_method :read_writes

      # Whether `node` is an `@x ||= v` that assigns nothing, since `@x` is never falsey in `scope`. A write that
      # makes it falsey first counts by itself.
      def held?(node, scope)
        return false unless node.is_a?(Prism::InstanceVariableOrWriteNode)

        bound = scope.ivar(node.name)
        !bound.nil? && Narrowing.narrow_falsey(bound).is_a?(Type::Bot)
      end
      private_class_method :held?

      def self_call?(call) = call.is_a?(Prism::CallNode) && InterveningIvarReset.self_call?(call)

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
