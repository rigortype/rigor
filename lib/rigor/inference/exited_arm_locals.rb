# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "reentrant_branches"

module Rigor
  module Inference
    # Issue #3118 — the locals a branch merge's exited arm declares. After an if / unless / case whose other arm exits
    # (`if c then y = 1; raise else z = 2 end`), a local only the exiting arm binds is still declared on the surviving
    # path, because Ruby's parser hoists it, and reads `nil` there. {.bind} binds each such name on the continuation;
    # a name the continuation already binds keeps its binding. Without it the name is unbound and reads `Dynamic[top]`.
    #
    # The arm counts as exiting by `StatementEvaluator#branch_terminates?`, which a `bot`-typed project helper also
    # passes though it may return (issue #3110), so the caller's block answers whether the arm certainly exits; when it
    # does not, the name keeps the arm's binding beside `nil`.
    #
    # Only a `branch` whose continuation cannot run again with the exited arm's binding still in place qualifies
    # ({ReentrantBranches.straight?}): inside a loop or a retrying `begin`, a later pass reads the arm's binding from an
    # earlier one, so the name stays unbound there.
    module ExitedArmLocals
      module_function

      # `continuation` is the surviving path's scope, `exited_scope` the exiting arm's, `branch` the if / unless / case
      # node. The block is called once, and only when a name is bound, so a merge with nothing to bind allocates
      # nothing.
      def bind(continuation, exited_scope, branch)
        known = continuation.locals
        exited = exited_scope.locals
        return continuation unless exited.any? { |name, _| !known.key?(name) } && ReentrantBranches.straight?(branch)

        nil_const = Type::Combinator.constant_of(nil)
        certain = yield
        result = continuation
        exited.each do |name, type|
          next if known.key?(name)

          result = result.with_local(name, certain ? nil_const : Type::Combinator.union(type, nil_const))
        end
        result
      end

      # The body a `case` clause's exit is read from: a `when` / `in` clause's statements, or the `else` node itself.
      def clause_body(clause)
        clause.is_a?(Prism::WhenNode) || clause.is_a?(Prism::InNode) ? clause.statements : clause
      end
    end
  end
end
