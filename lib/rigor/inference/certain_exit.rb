# frozen_string_literal: true

require "prism"

module Rigor
  module Inference
    # Issue #1230 — a strict, syntactic-only exit test for a branch arm (`StatementEvaluator#if_join`, and the
    # exited-arm binding of issue #3118). The branch's last statement is a `return` / `next` / `break`; a receiver-less
    # `raise` / `fail` / `exit` / `exit!` / `abort` / `throw` whose name no project file defines on any class or module,
    # at the top level or by `define_method` (`Scope#project_method_name?`); or an if / unless / case with an else whose
    # every arm certainly exits. A `redo` / `retry` does not: it re-runs a loop body or a `begin` that reads the
    # branch's writes. Unlike `StatementEvaluator#branch_terminates?` it reads no type, so a `bot`-typed helper call
    # does not qualify: the typer types a call to an overridable or Kernel-shadowing project method `bot` (issue #3110).
    module CertainExit
      CERTAIN_EXIT_NAMES = %i[raise fail exit exit! abort throw].freeze
      private_constant :CERTAIN_EXIT_NAMES

      module_function

      # Whether `node` certainly exits, with `scope` answering which exit names a project file defines.
      def certain?(node, scope)
        case node
        when Prism::ReturnNode, Prism::NextNode, Prism::BreakNode then true
        when Prism::CallNode then exit_call?(node, scope)
        when Prism::StatementsNode then certain?(node.body.last, scope)
        when Prism::ParenthesesNode then certain?(node.body, scope)
        when Prism::ElseNode then certain?(node.statements, scope)
        when Prism::IfNode then certain?(node.statements, scope) && certain?(node.subsequent, scope)
        when Prism::UnlessNode then certain?(node.statements, scope) && certain?(node.else_clause, scope)
        when Prism::CaseNode, Prism::CaseMatchNode then case_certain?(node, scope)
        else false
        end
      end

      def exit_call?(node, scope)
        node.receiver.nil? && CERTAIN_EXIT_NAMES.include?(node.name) && !scope.project_method_name?(node.name)
      end

      def case_certain?(node, scope)
        !node.else_clause.nil? && certain?(node.else_clause, scope) &&
          node.conditions.all? { |arm| certain?(arm.statements, scope) }
      end
    end
  end
end
