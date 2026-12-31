# frozen_string_literal: true

require_relative "captured_locals"

module Rigor
  module Inference
    # Issue #4032 — a loop rebind drops the ADR-101 optimistic mark of a local, so a condition on it past the loop, or
    # in a later iteration, reads the lookup's nil-free type as proof. This collects the loop's names that held the mark
    # on one of the loop's edges and gives them the report doubt (`Scope#with_report_doubt`), which only a reader that
    # reports asks for: bindings keep their types and marks, so it withholds a report and adds none.
    class LoopReportDoubt
      attr_reader :names

      def initialize(names, *scopes)
        @names = names
        @held = Set[]
        @exited = Set[]
        record(*scopes)
      end

      # Adds the names `scopes` hold a mark or a doubt for. A copy of a doubted binding is doubted, not marked.
      def record(*scopes) = add(scopes.flat_map { |scope| held_in(scope) })

      def add(names)
        @held.merge(names)
        self
      end

      # {#record} for one pass's fall-through and `next` exit, which a body that always runs cannot go around.
      def record_pass(exit_scope)
        @exited.merge(held_in(exit_scope))
        record(exit_scope)
      end

      # The names the continuation of loop `node` starts from, before its `break` scopes are recorded: none past an
      # endless loop, the pass exits' alone past a `begin … end while` / `until` body.
      def past(node, endless:)
        return self unless endless || node.begin_modifier?

        LoopReportDoubt.new(@names).add(endless ? [] : @exited)
      end

      # `scope` with the doubt on each collected name whose binding holds no mark.
      def doubt(scope)
        @held.reduce(scope) do |acc, name|
          CapturedLocals.optimistic_mark(acc, name) ? acc : acc.with_report_doubt(ref(name))
        end
      end

      private

      def held_in(scope)
        @names.select { |name| CapturedLocals.optimistic_mark(scope, name) || scope.report_doubts.key?(ref(name)) }
      end

      def ref(name) = [CapturedLocals.variable_kind(name), name]
    end
  end
end
