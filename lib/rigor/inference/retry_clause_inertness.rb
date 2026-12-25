# frozen_string_literal: true

require "prism"

require_relative "../analysis/dependency_recorder"
require_relative "../source/node_children"
require_relative "global_write_census"
require_relative "guard_rebinding"

module Rigor
  module Inference
    # Issue #1283 — which of the class variables and globals a retried `begin`'s primary body writes the retrying
    # rescue clauses are proven to leave alone ({StatementEvaluator#widen_entry_for_retry}). Such a clause entered with
    # the name reading `Dynamic[top]` (`Scope#at_raise_edge` floors what the body moved), so its scope at a `retry`
    # says nothing of the name, and the body's writes are on the edge's raise scopes already. Any other clause may
    # have changed it, through a call, a `class` body or an `alias`, and then the floor crosses the edge.
    #
    # The proof is a closed description of what a retrying clause may hold: every node of it is one of {ALLOWED}, an
    # operator write of a local or instance variable whose operator runs no foreign code, or a call that
    # {GuardRebinding.call_runs_foreign_code?} answers false for, {HOOK_CALLS} aside, on a receiver the scope types.
    # No write of a global or class variable is in it, so a clause that writes the name itself is outside it too.
    module RetryClauseInertness
      EMPTY = Set.new.freeze

      LITERALS = Set[
        Prism::NilNode, Prism::TrueNode, Prism::FalseNode, Prism::IntegerNode, Prism::FloatNode, Prism::StringNode,
        Prism::SymbolNode
      ].freeze
      # The variable reads, `self` and the literals: what a call may also name as its receiver.
      READS = Set[
        Prism::SelfNode, Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode,
        Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode
      ].freeze
      # The writes that bind a value and call nothing.
      PLAIN_WRITES = Set[
        Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode
      ].freeze
      OPERATOR_WRITES = Set[
        Prism::LocalVariableOperatorWriteNode, Prism::InstanceVariableOperatorWriteNode
      ].freeze
      ALLOWED = (LITERALS + READS + PLAIN_WRITES + Set[
        Prism::StatementsNode, Prism::ArgumentsNode, Prism::ParenthesesNode, Prism::IfNode, Prism::UnlessNode,
        Prism::ElseNode, Prism::AndNode, Prism::OrNode, Prism::RetryNode
      ]).freeze
      # Core methods that run a hook the project may define (`extended`, `initialize_copy`), which the oracle reads as
      # the core method alone.
      HOOK_CALLS = Set[:extend, :include, :prepend, :dup, :clone].freeze
      # What a `rescue` clause may bind its exception to, and name it by.
      REFERENCES = Set[Prism::LocalVariableTargetNode, Prism::InstanceVariableTargetNode].freeze
      EXCEPTIONS = Set[Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
      private_constant :LITERALS, :READS, :PLAIN_WRITES, :OPERATOR_WRITES, :ALLOWED, :HOOK_CALLS, :REFERENCES,
                       :EXCEPTIONS

      module_function

      # The class variable and global names among `writes`.
      def shared_names(writes)
        writes.select { |name| name.start_with?("$", "@@") }.to_set
      end

      # Those of `names` no `alias $a $b` of the program names on either side, which would make one another variable.
      def unaliased(names, scope)
        census = scope.discovered_global_write_census
        pre_eval = scope.environment&.project_patched_methods&.write_census
        names.reject do |name|
          entry = GlobalWriteCensus.alias_entry(name)
          if Analysis::DependencyRecorder.active?
            Analysis::DependencyRecorder.read_name(:global_census, GlobalWriteCensus.dependency_key(entry))
          end
          census.include?(entry) || pre_eval&.include?(entry)
        end.to_set
      end

      # Whether no `retry` of the chain starting at `first_clause` can follow a write of a global or class variable
      # made by its rescue clauses. Only the `retrying_arms` are walked: no other clause re-enters the body. The block
      # answers the scope one of them is entered with, its receivers typed there.
      def inert?(first_clause, retrying_arms)
        clause = first_clause
        while clause
          return false unless clause.exceptions.all? { |node| EXCEPTIONS.include?(node.class) }
          return false if retrying_arms.include?(clause) && !arm_inert?(clause, yield(clause))

          clause = clause.subsequent
        end
        true
      end

      def arm_inert?(clause, scope)
        return false unless clause.reference.nil? || REFERENCES.include?(clause.reference.class)

        rebound = Set.new
        collect_rebound(clause.statements, rebound)
        node_inert?(clause.statements, scope, rebound)
      end

      # The locals and instance variables `node` binds by a plain write: `scope` does not type what they then hold.
      def collect_rebound(node, rebound)
        return if node.nil?

        rebound << node.name if PLAIN_WRITES.include?(node.class)
        node.rigor_each_child { |child| collect_rebound(child, rebound) }
      end

      def node_inert?(node, scope, rebound)
        return true if node.nil?
        return false unless node_allowed?(node, scope, rebound)

        node.rigor_each_child { |child| return false unless node_inert?(child, scope, rebound) }
        true
      end

      def node_allowed?(node, scope, rebound)
        if node.is_a?(Prism::CallNode)
          !HOOK_CALLS.include?(node.name) && receiver_typed?(node.receiver, scope, rebound) &&
            !GuardRebinding.call_runs_foreign_code?(node, scope)
        elsif OPERATOR_WRITES.include?(node.class)
          !rebound.include?(node.name) && !gradual?(written_type(node, scope)) &&
            !GuardRebinding.implicit_call_may_rebind?(node, scope)
        else
          ALLOWED.include?(node.class)
        end
      end

      # Whether `scope` types a call's `receiver`: none, or a literal, a call (walked in turn), `self` or a variable
      # the clause does not rebind, whose type has no gradual part.
      def receiver_typed?(receiver, scope, rebound)
        return true if receiver.nil?

        shape = case receiver
                when Prism::CallNode then true
                when Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode then !rebound.include?(receiver.name)
                else LITERALS.include?(receiver.class) || READS.include?(receiver.class)
                end
        shape && !gradual?(GuardRebinding::ScanScope.dispatch_type(receiver, scope))
      end

      def written_type(node, scope)
        node.is_a?(Prism::LocalVariableOperatorWriteNode) ? scope.local(node.name) : scope.ivar(node.name)
      end

      # Whether a value of `type` may be anything: an unbound one, `Dynamic`, `top`, or a union holding either.
      # {GuardRebinding} dispatches such a union on its other members alone.
      def gradual?(type)
        case type
        when nil, Type::Dynamic, Type::Top then true
        when Type::Union then type.members.any? { |member| gradual?(member) }
        else false
        end
      end

      private_class_method :arm_inert?, :collect_rebound, :node_inert?, :node_allowed?, :receiver_typed?, :written_type,
                           :gradual?
    end
  end
end
