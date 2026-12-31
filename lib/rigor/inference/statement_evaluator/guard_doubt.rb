# frozen_string_literal: true

require "prism"

require_relative "../../source/node_walker"
require_relative "../captured_locals"
require_relative "../intervening_ivar_reset"

module Rigor
  module Inference
    class StatementEvaluator
      # Issue #4291 — a `case/in` guard runs after its pattern bound, and whether or not the clause is then taken. The
      # engine evaluates the clause as a whole, so later clauses and the code after the `case` read the earlier types of
      # the names the guarded clause may have rebound or changed, and of the narrowings a call in its guard may have
      # undone. Each of them takes a `:guard` mark (`Scope#with_report_doubt`), which changes no type and only withholds
      # reports. A `when` condition takes none.
      module GuardDoubt
        WRITES = {
          Prism::LocalVariableWriteNode => :local, Prism::LocalVariableOrWriteNode => :local,
          Prism::LocalVariableAndWriteNode => :local, Prism::LocalVariableOperatorWriteNode => :local,
          Prism::LocalVariableTargetNode => :local,
          Prism::InstanceVariableWriteNode => :ivar, Prism::InstanceVariableOrWriteNode => :ivar,
          Prism::InstanceVariableAndWriteNode => :ivar, Prism::InstanceVariableOperatorWriteNode => :ivar,
          Prism::InstanceVariableTargetNode => :ivar,
          Prism::GlobalVariableWriteNode => :global, Prism::GlobalVariableOrWriteNode => :global,
          Prism::GlobalVariableAndWriteNode => :global, Prism::GlobalVariableOperatorWriteNode => :global,
          Prism::GlobalVariableTargetNode => :global
        }.freeze
        # The nodes that run a method, which may rebind a variable the guard does not name.
        CALLS = Set[Prism::CallNode, Prism::YieldNode, Prism::SuperNode, Prism::ForwardingSuperNode].freeze
        NO_REFS = [].freeze
        private_constant :WRITES, :CALLS, :NO_REFS

        module_function

        # `scope` with the marks of `branch`'s guard: the one `branch` and every later clause are entered from, and
        # again its body's once the pattern's names are bound, which replaces their marks. A clause without a guard
        # answers `scope` itself.
        def apply(branch, scope)
          pattern, guard = split(branch.pattern)
          return scope unless guard

          refs(pattern, guard, scope).reduce(scope) { |acc, ref| acc.with_report_doubt(ref, :guard) }
        end

        # Prism reads `in pattern if guard` as an `IfNode` whose one statement is the pattern, and `unless` likewise.
        def split(node)
          case node
          when Prism::IfNode then other = node.subsequent
          when Prism::UnlessNode then other = node.else_clause
          else return NO_REFS
          end
          return NO_REFS unless other.nil? && node.statements&.body&.size == 1

          [node.statements.body.first, node.predicate]
        end

        def refs(pattern, guard, scope)
          found = []
          Source::NodeWalker.each(pattern) do |node|
            found << [:local, node.name] if node.is_a?(Prism::LocalVariableTargetNode)
          end
          called = false
          Source::NodeWalker.each(guard) do |node|
            kind = WRITES[node.class]
            found << [kind, node.name] if kind
            called ||= CALLS.include?(node.class)
            found.concat(mutated(node, scope))
          end
          found.concat(undone(guard, scope)) if called
          found.uniq
        end

        # The variables `node` changes in place. A constant's mark is read only while it is narrowed, so a narrowed one
        # takes its mark from the guard records in {.undone}, a change being a call.
        def mutated(node, scope)
          CapturedLocals.mutation_reads(node, scope).filter_map do |read|
            case read
            when Prism::LocalVariableReadNode then [:local, read.name]
            when Prism::InstanceVariableReadNode then [:ivar, read.name]
            when Prism::GlobalVariableReadNode then [:global, read.name]
            end
          end
        end

        # The narrowed bindings a call in the guard may have undone: the instance variables a call's reset would widen,
        # and every global and constant a guard narrowed. {InterveningIvarReset} answers for the instance variables, so
        # an operator on another object (`n > 0`) marks none; any call may write a global or a constant.
        def undone(guard, scope)
          reset = InterveningIvarReset.after_operand(guard, scope, run_lambdas: true)
          ivars = scope.ivars.keys.reject { |name| reset.ivar(name) == scope.ivar(name) }.map { |name| [:ivar, name] }
          ivars + scope.guard_records.except(*scope.ivars.keys.map { |name| [:ivar, name] }).keys
        end

        private_class_method :split, :refs, :mutated, :undone
      end
    end
  end
end
