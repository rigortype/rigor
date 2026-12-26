# frozen_string_literal: true

require "prism"

require_relative "../dynamic_origin"
require_relative "../intervening_ivar_reset"
require_relative "../narrowing"
require_relative "../../source/node_walker"
require_relative "pattern_bindings"

module Rigor
  module Inference
    class StatementEvaluator
      # The entry scopes of an `in` clause of a `case … in` (issues #1501, #4291): the body's, and the one the next
      # clause and the `else` start from. A clause without a guard binds the pattern and narrows as
      # {Narrowing.case_clause_scopes} says. A clause with one (`in pat if g` / `in pat unless g`) is evaluated
      # pattern, then guard, then body, and leaves each name the engine does not know out of the scope: the names the
      # pattern binds, and the locals the guard changes. A read of an unbound local is `Dynamic[top]`, and no guard
      # narrows it.
      module InClauseScopes
        module_function

        # `[body_scope, next_clause_scope, unknown_names]` for `branch`, an `InNode`, entered from `entry`.
        def of(subject_type, subject, branch, entry, evaluator)
          matched, unmatched = Narrowing.case_clause_scopes(subject, branch, entry)
          pattern, guard, negated = split_guard(branch.pattern)
          if guard.nil?
            bound = PatternBindings.apply_in_pattern_bindings(subject_type, subject, pattern, matched, evaluator)
            return [bound, unmatched, []]
          end

          captured = captured_names(pattern)
          body, post, failed = guard_edges(guard, negated, without(matched, captured), evaluator)
          unknown = captured | changed_by_guard(entry, post)
          # The next clause is reached where the pattern did not match, and where it matched and the guard failed.
          [without(body, unknown), without(unmatched.join(failed), unknown), unknown]
        end

        # `results`, the `[type, scope]` of each clause and the `else`, with each of `names` that one lacks bound to
        # `Dynamic[top]`: where the clauses meet again, an absent name must not join as `nil`.
        def rebind_unknown(results, names)
          return results if names.empty?

          results.map do |type, scope|
            restored = names.reduce(scope) do |acc, name|
              next acc if acc.local(name)

              acc.with_local(name, DynamicOrigin.untyped(DynamicOrigin::INFERRED_RETURN_UNTYPED))
            end
            [type, restored]
          end
        end

        # Every local a pattern binds. A pin holds reads, not targets.
        def captured_names(pattern)
          names = []
          Source::NodeWalker.each(pattern) do |node|
            names << node.name if node.is_a?(Prism::LocalVariableTargetNode)
          end
          names
        end

        # The locals whose binding after the guard is not their binding at the clause's entry. A guard that only
        # narrows a local leaves `post` with the entry binding. `post` binds every name either edge binds.
        def changed_by_guard(entry, post)
          post.locals.keys.reject { |name| post.local(name) == entry.local(name) }
        end

        def without(scope, names) = names.reduce(scope) { |acc, name| acc.without_local(name) }

        # `[pattern, guard, negated]` for Prism's wrapper of a guarded pattern, an `IfNode` / `UnlessNode` with no
        # `else` / `elsif` and exactly one statement; any other node is a pattern with no guard.
        def split_guard(node)
          case node
          when Prism::IfNode then other = node.subsequent
          when Prism::UnlessNode then other = node.else_clause
          else return [node, nil, false]
          end
          statements = node.statements
          return [node, nil, false] unless other.nil? && statements && statements.body.size == 1

          [statements.body.first, node.predicate, node.is_a?(Prism::UnlessNode)]
        end

        # A guarded clause whose subject reads `bot` in the body because the guard narrowed it, not the pattern or
        # an earlier clause (#1501): `flow.unreachable-clause` leaves it alone, since its message blames the pattern.
        def guard_narrowed_only?(clause, name, scope_index)
          guard = split_guard(clause.pattern)[1]
          return false if guard.nil?

          !scope_index[guard]&.local(name).is_a?(Type::Bot)
        end

        # `[passing, post, failing]` scopes of `guard`, evaluated as a condition from `bound`: the calls in it
        # first reset the instance variables they may write, as before a `when` test.
        def guard_edges(guard, negated, bound, evaluator)
          before = InterveningIvarReset.after_operand(guard, bound)
          _type, post, truthy, falsey = evaluator.eval_with_edges(guard, before)
          negated ? [falsey, post, truthy] : [truthy, post, falsey]
        end
      end
    end
  end
end
