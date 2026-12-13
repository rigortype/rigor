# frozen_string_literal: true

require_relative "../scope/field_policy"
require_relative "../typing_state"

module Rigor
  module Inference
    # The value the statement evaluator last gave a loop node, and the scope it evaluated the loop from, so
    # `ExpressionTyper#type_of_loop` reads it instead of evaluating the loop again (issue #2031 review). A loop's value
    # costs an evaluation of its body, its fixpoint and its `break` passes included, and the typer types a loop again
    # wherever it types a node that holds one: the value of a write that wraps it (`id(z = (while …))`), a call it is
    # the receiver of (`(while …).itself`), each narrowing and rule that types that operand. Each such typing of a
    # loop nested in another loop re-ran the inner loop's passes, once more per level of nesting.
    #
    # A `begin … rescue`, a rescue modifier and a conditional that holds one are read back the same way (ADR-139,
    # #3789): each typing of one evaluates its body again, and the body's operands with it.
    #
    # A loop's record is reused only for the very scope object the loop was evaluated from, so it answers exactly what
    # an evaluation would. It is not compared with `Scope#==`, which ignores several fields (`match_frame`,
    # `declared_refinements`, `struct_fold_safe_locals`, the opaque-block flags, `lexical_nesting`, the origins tables,
    # `discovery`): across the cost spec's 10933 reads every match was an identity match, and `lib/` read no record at
    # all (issue #2262). It lives in a per-thread map keyed by the loop node. The map's keys are weak but its values
    # are strong, and a recorded scope reaches its discovery, its environment and the parse tree that holds the key,
    # so a record never goes on its own (issue #2412): the map is a run-scoped slot ({TypingState.release_run_scoped}),
    # emptied when the run that filled it ends.
    module LoopValueRecord
      # ADR-129 WD1 — a Table, and a read-through cache of the computation's own value: a record read back answers
      # what evaluating the loop again from the same scope would.
      RECORD = TypingState.table(
        :loop_value_record,
        run_scoped: true, read_through: true, entries: TypingState::WeakKeyMapEntries,
        reason: "keyed by loop node; a read-through cache of the loop's own evaluation"
      )
      private_constant :RECORD

      # ADR-129 WD3 — a Resource read only as a delta: {#loops_evaluated} feeds a before/after comparison taken within
      # one conditional's evaluation, so with no loop evaluated in between the delta is zero.
      LOOPS_EVALUATED = TypingState.resource(
        :loops_evaluated,
        read_exemption: :delta_internal, run_scoped: true,
        reason: "a count of the loops this thread evaluated, incremented in place and read as a delta"
      )
      private_constant :LOOPS_EVALUATED

      # ADR-139 (#3789) — a Resource read only as a delta, like {LOOPS_EVALUATED}: the statement effects an operand
      # evaluation left out that would have changed its scope.
      EFFECTS_WITHHELD = TypingState.resource(
        :operand_effects_withheld,
        read_exemption: :delta_internal, run_scoped: true,
        reason: "a count of the statement effects operand evaluations left out, read as a delta"
      )
      private_constant :EFFECTS_WITHHELD

      # Issue #2767 — the ADR-55 fixpoint summaries are an ambient input of a loop's value: an ADR-55 fixpoint
      # evaluates a recursive method's body several times from the same body scope object, each time under a wider
      # assumption, so a value recorded in one iteration would answer an identity-matching read in the next one with
      # the narrower iterate, and the fixpoint would converge on it (`[(while …; break(n.zero? ? 1 : q(n - 1)); end)]`
      # typed `[bot]`). The generation moves whenever a summary's assumption is seeded or changed
      # ({advance_generation}), and a record answers only a read in the generation it was written in. The advance in
      # `fixpoint_step` is the one a witness needs (the spec above); the advances at the seed, the entangled degrade
      # and the cap collapse are precautions, since each leaves no in-flight evaluation of that body scope behind.
      #
      # ADR-129 WD3 — a Resource whose value is fixed while the state id is: every advance is a {TypingState::State#rewrite}.
      GENERATION = TypingState.resource(
        :summary_generation,
        read_exemption: :id_determined, run_scoped: true,
        reason: "a count of the ADR-55 summary assumption changes on this thread; a record keys on it"
      )
      private_constant :GENERATION

      module_function

      def record(node, scope, type)
        TypingState.current.write(LOOPS_EVALUATED, loops_evaluated + 1)
        conditional(node, scope, type)
      end

      # The current ADR-55 summary generation (#2767), which a record made now carries and a read must match.
      def generation = TypingState.current[GENERATION] || 0

      # A summary assumption was seeded or changed: no record written before answers a read from now on (#2767).
      def advance_generation
        state = TypingState.current
        state.write(GENERATION, (state[GENERATION] || 0) + 1)
        state.rewrite(GENERATION)
      end

      # How many loops this thread has evaluated, so a conditional can tell whether its evaluation held one.
      def loops_evaluated = TypingState.current[LOOPS_EVALUATED] || 0

      def effects_withheld = TypingState.current[EFFECTS_WITHHELD] || 0

      def withhold_effect = TypingState.current.write(EFFECTS_WITHHELD, effects_withheld + 1)

      # The same record for a conditional that evaluated a loop in a branch: `id(c ? (while …) : 0)` types the
      # conditional again from the scope it was evaluated from, and each typing evaluated the loop again from a
      # branch scope of its own, which multiplied the passes of every loop nested in it (issue #2262).
      def conditional(node, scope, type, portable: false)
        record = [scope, type, generation, portable]
        state = TypingState.current
        state.log_write(RECORD, node, record)
        state.weak_key_map(RECORD)[node] = record
        type
      end

      # Runs the evaluation a {fetch} that answered nil falls back to: the read-through Table's miss (ADR-129 WD1),
      # which touches when it writes another Table while a capture is open.
      def miss(&) = TypingState.current.memo_miss(RECORD, &)

      # The recorded value of `node` evaluated from `scope` itself in the current summary generation, or nil. A
      # `portable` record, whose value is the one the reader's own evaluation would give, also answers a scope that
      # holds the same state in every field ({Scope::FieldPolicy.same_state?}): each typing of a narrowed branch builds
      # its scope anew. A loop's record is not one: an operand evaluation made it, and the reader evaluates the loop as
      # a statement.
      def fetch(node, scope)
        state = TypingState.current
        slot = state[RECORD]&.[](node)
        state.log_read(RECORD, node, slot || TypingState::ABSENT)
        return nil if slot.nil?

        recorded, type, recorded_generation, portable = slot
        return nil unless recorded_generation == generation

        held = recorded.equal?(scope) || (portable && Scope::FieldPolicy.same_state?(recorded, scope))
        held ? type : nil
      end
    end
  end
end
