# frozen_string_literal: true

require_relative "../type/combinator"

module Rigor
  module Inference
    # ADR-75 v1 cause set — precision-additive provenance for Dynamic[T] introduction sites. Each symbol
    # identifies a distinct family of reason that an expression widened to Dynamic, surfaced by
    # `rigor coverage --protection` so users can distinguish tractable holes (e.g. an explicit `untyped` RBS
    # signature) from intractable ones (e.g. unsupported syntax).
    #
    # Provenance is a side-channel: it never participates in subtyping, consistency, normalization, or
    # erasure, and no diagnostic fires from it.
    module DynamicOrigin
      # A gem with no resolvable RBS.
      EXTERNAL_GEM_WITHOUT_RBS = :external_gem_without_rbs
      # Value across macro/DSL expansion or plugin-declared dynamic return.
      FRAMEWORK_DSL_BOUNDARY  = :framework_dsl_boundary
      # Budget/fuel guard widened to Dynamic.
      ANALYZER_BUDGET_CUTOFF  = :analyzer_budget_cutoff
      # Authored `untyped` contract.
      EXPLICIT_UNTYPED        = :explicit_untyped
      # The engine cannot yet infer a value's type although it is not unmodeled syntax and no RBS declared
      # it `untyped`: a resolved user/ancestor method whose return body it cannot fold, or an undeclared
      # method *parameter* with no call-site type flowing in (`def f(x); x.foo`). The lever is inference —
      # parameter inference (ADR-67) or ivar-field typing (ADR-58) — not a hand-written type, so it is an
      # engine gap that routes to that roadmap rather than to "add RBS". (The `_return_` in the name is
      # historical; it now covers the parameter case too.)
      INFERRED_RETURN_UNTYPED = :inferred_return_untyped
      # Inference fallback on unmodeled construct.
      UNSUPPORTED_SYNTAX      = :unsupported_syntax
      # Issue #3553 — the `withheld` family: the engine had a precise answer and declined to give it. The mutation
      # floors' gradual member (`Array[Integer | Dynamic[top]]` after an unknown store, a re-join, a Set adder) is
      # withheld by rule, not unknown: the floor keeps a later read from trusting evidence a mutation it could not
      # follow may have broken. Experimental vocabulary until v0.9 freezes the cause names.
      WITHHELD_MUTATION_FLOOR = :withheld_mutation_floor
      # Issue #4158 — the engine does not track which state a loop left with: a `break` whose scope does not say what a
      # name holds past it. Experimental vocabulary, as above.
      UNTRACKED_LOOP_EXIT = :untracked_loop_exit

      CAUSES = [
        EXTERNAL_GEM_WITHOUT_RBS,
        FRAMEWORK_DSL_BOUNDARY,
        ANALYZER_BUDGET_CUTOFF,
        EXPLICIT_UNTYPED,
        INFERRED_RETURN_UNTYPED,
        UNSUPPORTED_SYNTAX,
        WITHHELD_MUTATION_FLOOR,
        UNTRACKED_LOOP_EXIT
      ].freeze

      # ADR-73 P6 / ADR-75 WD2 — tractability: given the cause, can a user close this `Dynamic` hole, and on
      # which axis. `coverage --protection` surfaces it so a user does not chase a hole a hand-written type
      # cannot fix. Three coarse, action-oriented categories:
      #
      # - `:add_rbs`      — write or install RBS (a missing gem signature, or an authored `untyped` to
      #                     tighten).
      # - `:enable_plugin`— a framework / DSL boundary; needs a plugin or `pre_eval:`, not a hand-written type.
      # - `:engine_gap`   — not user-closable (a budget cutoff or unmodeled syntax); report it.
      # - `:withheld`     — not a gap at all: the engine declined a precise answer by rule (issue #3553). Neither a
      #                     type nor a report closes it; the rule that withholds is the lever.
      ADD_RBS       = :add_rbs
      ENABLE_PLUGIN = :enable_plugin
      ENGINE_GAP    = :engine_gap
      WITHHELD      = :withheld

      TRACTABILITY = {
        EXTERNAL_GEM_WITHOUT_RBS => ADD_RBS,
        EXPLICIT_UNTYPED => ADD_RBS,
        FRAMEWORK_DSL_BOUNDARY => ENABLE_PLUGIN,
        ANALYZER_BUDGET_CUTOFF => ENGINE_GAP,
        INFERRED_RETURN_UNTYPED => ENGINE_GAP,
        UNSUPPORTED_SYNTAX => ENGINE_GAP,
        WITHHELD_MUTATION_FLOOR => WITHHELD,
        UNTRACKED_LOOP_EXIT => ENGINE_GAP
      }.freeze

      module_function

      # @return the tractability category for a cause, or nil when the cause is unknown /
      #   absent.
      def tractability(cause)
        TRACTABILITY[cause]
      end

      # Issue #3553 — the cause-taking constructors: a `Dynamic` built through these names its cause at the line
      # that builds it, so `spec/rigor/inference/uncaused_dynamic_constructors_spec.rb` does not count the line
      # against its allow-list. Each answers exactly what {Type::Combinator.untyped} / {Type::Combinator.dynamic}
      # would (the cause is provenance, never part of the value) and allocates nothing beyond it.
      #
      # With a `scope:` and the `node:` being typed, the cause is recorded through {Scope#record_dynamic_origin},
      # the advisory table `rigor coverage --protection` reads. A builder that works on types alone (the mutation
      # floors) has no node in hand and passes neither; its cause is then attributed at the line only, and reaches
      # a coverage site once provenance travels with values (horizon A3).
      def untyped(cause, scope: nil, node: nil)
        record(cause, scope, node)
        Type::Combinator.untyped
      end

      def dynamic(static_facet, cause, scope: nil, node: nil)
        record(cause, scope, node)
        Type::Combinator.dynamic(static_facet)
      end

      def record(cause, scope, node)
        raise ArgumentError, "unknown Dynamic cause #{cause.inspect}" unless TRACTABILITY.key?(cause)

        scope.record_dynamic_origin(node, cause) if scope && node
      end
      private_class_method :record
    end
  end
end
