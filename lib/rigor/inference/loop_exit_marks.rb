# frozen_string_literal: true

require_relative "captured_locals"
require_relative "optimistic_origin"

module Rigor
  module Inference
    # Issue #4032 — the ADR-101 optimistic marks a loop's rebinds carry across its edges. A rebind through
    # {#bind} holds the mark that any scope given to {.new} or {#record} holds for the name, joined as
    # `Scope#join` joins two arms' marks: a name two of them mark keeps its miss answer only when they agree.
    #
    # A `while` / `until` loop records the scope before the loop with each pass's fall-through, `next` and `break`
    # exits ({StatementEvaluator#converged_loop_scope}); past a loop whose predicate cannot be falsey only the
    # `break` scopes are given ({EndlessLoopExit.apply}). Class variables and globals carry no mark.
    class LoopExitMarks
      # The loop's fixpoint-tracked names.
      attr_reader :names

      def initialize(names, *scopes)
        @names = names
        @marks = {}
        record(*scopes)
      end

      def initialize_copy(source)
        super
        @marks = @marks.dup
      end

      def record(*scopes)
        scopes.each do |scope|
          @names.each do |name|
            mark = entry(scope, name)
            @marks[name] = join(@marks[name], mark) if mark
          end
        end
        self
      end

      # `scope` with `name` bound to `type` for the loop's next iteration or continuation, holding the recorded mark
      # besides any mark `CapturedLocals.bind` keeps for an instance variable. A name with no recorded mark binds as
      # `StatementEvaluator#bind_capture` binds it.
      def bind(scope, name, type)
        local = CapturedLocals.local_name?(name)
        rebound = local ? scope.with_local(name, type) : CapturedLocals.bind(scope, name, type)
        mark = @marks[name]
        return rebound unless mark

        mark = join(entry(rebound, name), mark)
        cause = OptimisticOrigin.bound_cause(mark)
        miss = OptimisticOrigin.bound_miss(mark)
        return rebound.with_optimistic_local(name, cause, miss: miss) if local

        rebound.with_optimistic_ivar(name, cause, miss: miss)
      end

      NONE = Ractor.make_shareable(new([].freeze))

      private

      # The mark table entry `scope` holds for `name`, or nil.
      def entry(scope, name)
        cause = CapturedLocals.optimistic_mark(scope, name)
        return nil unless cause

        miss = if CapturedLocals.local_name?(name)
                 scope.optimistic_local_miss(name)
               else
                 scope.optimistic_ivar_miss(name)
               end
        OptimisticOrigin.bound_mark(cause, miss)
      end

      def join(mine, other) = mine ? OptimisticOrigin.join_bound_marks(mine, other) : other
    end
  end
end
