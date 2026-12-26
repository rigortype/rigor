# frozen_string_literal: true

require_relative "captured_locals"
require_relative "optimistic_origin"

module Rigor
  module Inference
    # Issue #4032 — the ADR-101 optimistic marks a loop's rebinds carry across its edges. A rebind through
    # {#bind} holds the mark that any scope given to {.new}, {#record} or {#record_pass} holds for the name, joined
    # as `Scope#join` joins two arms' marks: a name two of them mark keeps its miss answer only when they agree.
    #
    # The sources are {StatementEvaluator#converged_loop_scope}'s: the scope before the loop and each pass's
    # fall-through and `next` exit enter the next pass, and the `break` scopes join those for the continuation
    # ({#past}). A body that always runs leaves the scope before the loop out of the continuation, and past a loop
    # whose predicate cannot be falsey only the `break` scopes are given ({EndlessLoopExit.apply}). Class variables
    # and globals carry no mark.
    class LoopExitMarks
      # The loop's fixpoint-tracked names.
      attr_reader :names

      def initialize(names, *scopes)
        @names = names
        @marks = {}.freeze
        @exited = @marks
        record(*scopes)
        @entered = @marks
      end

      # The table is replaced on a change, never written in place, so {#grew?} and {#as_last_entered} compare and
      # keep whole tables.
      def record(*scopes)
        marks = scopes.reduce(@marks) { |table, scope| added(table, scope) }
        @marks = marks unless marks.equal?(@marks) # {NONE} is frozen
        self
      end

      # {#record} for one pass's exit, remembering the marks that pass entered with.
      def record_pass(exit_scope)
        @entered = @marks
        @exited = added(@exited, exit_scope)
        record(exit_scope)
      end

      # The table the continuation of loop `node` binds through, before its `break` scopes are recorded: none past
      # an endless loop ({EndlessLoopExit.apply} marks those), the pass exits' alone past a body that always runs.
      def past(node, endless:)
        return NONE if endless

        node.begin_modifier? ? dup.from_exits : self
      end

      # Whether the last pass added a mark, so no pass has entered with the marks as they stand.
      def grew? = !@entered.equal?(@marks)

      def any? = !@marks.empty?

      # A copy holding the marks the last pass entered with, for the display path's re-record of that pass.
      def as_last_entered = dup.rewind

      # `scope` with `name` bound to `type` for the loop's next iteration or continuation, holding the mark
      # `CapturedLocals.bind` keeps for an instance variable, or else the recorded one. A name with no recorded mark
      # binds as `StatementEvaluator#bind_capture` binds it.
      def bind(scope, name, type)
        bound = CapturedLocals.local_name?(name) ? scope.with_local(name, type) : CapturedLocals.bind(scope, name, type)
        remark(bound, name)
      end

      # `scope` with the recorded mark of `name` added to the binding it holds. A mark the binding already holds (an
      # instance variable's, which `CapturedLocals.bind` keeps) stays as it is: joining the recorded one in could drop
      # its miss answer, and with it the mark at the next guard.
      def remark(scope, name)
        recorded = @marks[name]
        return scope unless recorded

        mark = entry(scope, name) || recorded
        cause = OptimisticOrigin.bound_cause(mark)
        miss = OptimisticOrigin.bound_miss(mark)
        return scope.with_optimistic_local(name, cause, miss: miss) if CapturedLocals.local_name?(name)

        scope.with_optimistic_ivar(name, cause, miss: miss)
      end

      NONE = Ractor.make_shareable(new([].freeze))

      protected

      def rewind
        @marks = @entered
        self
      end

      def from_exits
        @marks = @exited
        self
      end

      private

      # `table` with the marks `scope` holds for the loop's names joined in; `table` itself when that adds nothing.
      def added(table, scope)
        @names.reduce(table) do |marks, name|
          mark = entry(scope, name)
          next marks unless mark

          joined = join(marks[name], mark)
          joined == marks[name] ? marks : marks.merge(name => joined).freeze
        end
      end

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
