# frozen_string_literal: true

require_relative "optimistic_origin"
require_relative "report_doubt"

module Rigor
  module Inference
    # The one certainty gate (ADR-101 § Amendment 2026-12-06, layer 2; docs/internal-spec/inference-engine.md § "One
    # certainty gate"). A verdict drawn from an expression's type stands only when the expression carries no doubt
    # ({OptimisticOrigin}) its reader must honour. Every reader of a certainty judgment asks here, so a reader cannot
    # forget the mark as the value-position `case` / `when` did (#1177). One does not, by decision: a total `case` with
    # no `else` ({Narrowing.exhausted_when_case?}).
    #
    # Each question takes `declines_on:`, with no default, so a reader says which doubts stop it:
    #
    # - `:carrier`: the value may be the carrier itself, a read or a copy of one. A reader that types the program
    #   asks this. On a value computed from a carrier the miss answer is unknown, and declining there would type the
    #   other arm into the program, so such a reader keeps the type's verdict until miss agreement (#3773 S8).
    # - `:any_doubt`: the value may also be computed from a carrier. One that drops an `&&` / `||` operand asks this.
    # - `:report`: any of these, or a report-only mark reaches the node ({OptimisticOrigin::REPORT_ONLY}), or the type
    #   itself may be stale ({ReportDoubt}). Only a reader that reports may ask this, since withholding a report costs
    #   recall only, and a reader that types the program must compute what it would without the mark.
    module CertaintyGate
      module_function

      # The truthiness `type` proves for `node` under `scope` (`:truthy` / `:falsey`), or nil when the type proves
      # none or a doubt stops the reader. The only caller of `Narrowing.predicate_certainty`.
      def truthiness(node, type, scope, declines_on:)
        verdict = Narrowing.predicate_certainty(type)
        verdict unless verdict.nil? || doubtful?(node, scope, declines_on: declines_on)
      end

      # Issue #3856 — whether the old value of an `||=` / `&&=` carries no doubt of any kind, so its type may decide
      # which operand the write answers. Only a local or instance variable has a mark to read; a class variable,
      # global or constant is never proven. The `||=` question is the old binding's alone, since the write's own
      # answer falls through to the right-hand side's doubt and misses a marked old binding; the `&&=` write's answer
      # joins that mark already.
      def old_value_proven?(write, scope)
        case write
        when Prism::LocalVariableOrWriteNode then scope.optimistic_local(write.name).nil?
        when Prism::InstanceVariableOrWriteNode then scope.optimistic_ivar(write.name).nil?
        when Prism::LocalVariableAndWriteNode, Prism::InstanceVariableAndWriteNode
          !doubtful?(write, scope, declines_on: :any_doubt)
        else false
        end
      end

      # Whether a doubt on `node` stops a verdict read off its type: the question of a reader whose verdict is not a
      # truthiness (a `when` clause's certainty, a dead clause, a folded constant).
      def doubtful?(node, scope, declines_on:)
        case declines_on
        when :carrier then !OptimisticOrigin.typing_cause(node, scope).nil?
        when :any_doubt then !OptimisticOrigin.resolve(node, scope).nil?
        when :report
          OptimisticOrigin.report_doubt?(node, scope) || ReportDoubt.doubtful?(node, scope) ||
            !OptimisticOrigin.resolve(node, scope).nil?
        else raise ArgumentError, "declines_on: #{declines_on.inspect}"
        end
      end
    end
  end
end
