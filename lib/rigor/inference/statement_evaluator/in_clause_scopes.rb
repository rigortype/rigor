# frozen_string_literal: true

require "prism"

require_relative "../intervening_ivar_reset"
require_relative "../narrowing"
require_relative "pattern_bindings"

module Rigor
  module Inference
    class StatementEvaluator
      # The entry scopes of an `in` clause of a `case … in` (issues #1501, #4291): the body's, and the one the next
      # clause and the `else` start from. A clause with a guard (`in pat if g` / `in pat unless g`) is evaluated
      # pattern, then guard, then body; a clause without one binds the pattern and narrows as
      # {Narrowing.case_clause_scopes} says.
      module InClauseScopes
        module_function

        # `[body_scope, next_clause_scope]` for `branch`, an `InNode`, entered from `entry`.
        def of(subject_type, subject, branch, entry, evaluator)
          matched, unmatched = Narrowing.case_clause_scopes(subject, branch, entry)
          pattern, guard, negated = split_guard(branch.pattern)
          bound = PatternBindings.apply_in_pattern_bindings(subject_type, subject, pattern, matched, evaluator)
          return [bound, unmatched] if guard.nil?

          body, guard_failed = guard_edges(guard, negated, bound, evaluator)
          # A plain join, never a nil-injection: a name only the pattern or the guard binds is dropped rather than
          # read as `nil` on the path where the pattern did not match.
          [body, unmatched.join(guard_failed)]
        end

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

        # `[passing, failing]` edges of `guard`, evaluated as a condition from `bound`: the calls in it first reset
        # the instance variables they may write, as before a `when` test.
        def guard_edges(guard, negated, bound, evaluator)
          before = InterveningIvarReset.after_operand(guard, bound)
          _type, _post, truthy, falsey = evaluator.eval_with_edges(guard, before)
          negated ? [falsey, truthy] : [truthy, falsey]
        end
      end
    end
  end
end
