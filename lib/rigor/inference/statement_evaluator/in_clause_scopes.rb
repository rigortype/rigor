# frozen_string_literal: true

require "prism"

require_relative "../dynamic_origin"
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
          bound = PatternBindings.apply_in_pattern_bindings(subject_type, subject, pattern, matched, evaluator,
                                                            guarded: !guard.nil?)
          return [bound, unmatched] if guard.nil?

          body, post, failed = guard_edges(guard, negated, bound, evaluator)
          [body, after_guard_failed(entry, unmatched, post, failed)]
        end

        # The next clause is reached where the pattern did not match, and where it matched and the guard failed. The
        # scope joins the two without nil-injection, and reads `Dynamic[top]` for each local the pattern bound or the
        # guard wrote: one whose binding in the scope the guard leaves (`post`) is not its binding at the clause's
        # entry. A guard that only narrows a local leaves `post` with the entry binding, so the join keeps the
        # entry type.
        def after_guard_failed(entry, unmatched, post, failed)
          changed = (post.locals.keys | failed.locals.keys).reject { |name| post.local(name) == entry.local(name) }
          changed.reduce(unmatched.join(failed)) do |joined, name|
            joined.with_local(name, DynamicOrigin.untyped(DynamicOrigin::INFERRED_RETURN_UNTYPED))
          end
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
