# frozen_string_literal: true

require_relative "../type"
require_relative "budget_trace"

module Rigor
  module Inference
    # ADR-56 WD3 — the single capped-fixpoint mechanism shared by the non-escaping block captured-local
    # write-back (slice A) and the loop-body fixpoint (slice B). Computes the continuation binding of a set of
    # locals that a body (a block body or a loop body) may rebind across an unknown number (0..N) of
    # iterations.
    #
    # The body may run zero times, so the seed (pre-state) binding is kept as a join constituent throughout; it
    # may compound (`a = [a]`), so the join is iterated to a fixed point under a hard cap (ADR-41 WD4). On the
    # final permitted iteration value-pinned constituents are widened to their nominal base to force
    # convergence; a local that still moves is collapsed to `Dynamic[top]` — the established escaping-block
    # floor — and a {BudgetTrace::BLOCK_WRITEBACK_CAP} hit is recorded.
    #
    # The mechanism is parameterized over an `evaluate_body` callable so slice B can reuse it: given the
    # current per-name bindings it returns the per-name exit bindings produced by one body evaluation from
    # those bindings (names the body leaves unwritten in a given pass simply do not appear in the returned
    # hash). Slice C's content join reuses it too, with each "name" one evidence slot of a collection
    # (`StatementEvaluator#join_content_to_fixpoint`) and a `bot` seed standing for "nothing stored yet".
    module BodyFixpoint
      # One body evaluation per iteration; ADR-55's shape (cap 3).
      CAP = 3

      module_function

      # @param names — the outer locals the body can rebind.
      # @param seed_bindings — pre-state binding per name.
      # @param widen — value-pinned widener (Constant -> Nominal).
      # @param evaluate_body — `bindings -> exit_bindings` — evaluates the body once from `bindings`
      #   (the per-name current assumption) and returns the per-name exit binding it produced.
      # @param carried — state a caller carries besides the types (issue #4032's optimistic marks), or nil. After a
      #   pass that moved no binding, `grew?` runs another within {CAP}; at the last pass `any?` leaves covered
      #   bindings unwidened.
      # @return the continuation binding per name.
      def converge(names:, seed_bindings:, widen:, evaluate_body:, carried: nil)
        return {} if names.empty?

        # Running assumption per name; seeded with the pre-state binding, which stays a join constituent
        # throughout (0-iteration soundness).
        assumption = seed_bindings.dup

        (0...CAP).each do |iteration|
          last_iteration = iteration == CAP - 1
          exit_bindings = evaluate_body.call(assumption)
          # Where `carried` holds state, a last pass whose every exit the assumption covers widens nothing: the body
          # run from the assumption yields nothing outside it, so it holds for every later pass too.
          break if last_iteration && carried&.any? && covered?(assumption, names, exit_bindings)

          next widen_into(assumption, names, exit_bindings, widen) if last_iteration

          stable = join_all(assumption, names, exit_bindings)
          break if stable && !carried&.grew?
        end

        assumption
      end

      # Joins one pass's exits into the running assumption; true when no binding moved.
      def join_all(assumption, names, exit_bindings)
        names.reduce(true) do |stable, name|
          exit_type = exit_bindings[name]
          next stable if exit_type.nil? # body did not write it this pass

          joined = Type::Combinator.union(assumption[name], exit_type)
          next stable if joined == assumption[name]

          assumption[name] = joined
          false
        end
      end
      private_class_method :join_all

      # On the final permitted iteration widen BOTH the running assumption and the fresh exit type to their nominal
      # bases before joining: Rigor's `union` keeps `Constant[1]` and `Nominal[Integer]` as distinct members, so an
      # accumulator (`+=`/`*=`) producing a fresh constant per pass would never converge without collapsing both
      # sides first. If the join is still wider than the widened assumption (structural compounding, `a = [a]`), the
      # local floors to `Dynamic[top]`.
      def widen_into(assumption, names, exit_bindings, widen)
        names.each do |name|
          exit_type = exit_bindings[name]
          next if exit_type.nil?

          base = widen.call(assumption[name])
          joined = Type::Combinator.union(base, widen.call(exit_type))
          if joined == base
            assumption[name] = joined
          else
            BudgetTrace.hit(BudgetTrace::BLOCK_WRITEBACK_CAP)
            assumption[name] = Type::Combinator.untyped
          end
        end
      end
      private_class_method :widen_into

      def covered?(assumption, names, exit_bindings)
        names.all? do |name|
          exit_type = exit_bindings[name]
          exit_type.nil? || Type::Combinator.union(assumption[name], exit_type) == assumption[name]
        end
      end
      private_class_method :covered?
    end
  end
end
