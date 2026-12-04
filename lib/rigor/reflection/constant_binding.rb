# frozen_string_literal: true

module Rigor
  module Reflection
    # #143 S3 (issue #3563) — the constant a reference resolves to, for the features that list or edit declarations
    # (`textDocument/definition`). {Reflection.resolve_constant_type} answers the type the constant ladder finds;
    # {.resolve} runs that same ladder and answers the qualified name it found the type under, so the two cannot
    # name different constants for one spelling.
    #
    # - `name` — the qualified name the ladder answered under, as the discovery tables key it; nil for
    #   `:undecided`.
    # - `kind` — which source answered: `:class` (the class registry: a class or module RBS or the registry
    #   knows), `:project_class` (a class or module only the project's source declares), `:value` (a constant the
    #   project writes), `:rbs_constant` (a constant RBS declares), `:written` (a constant the project writes that
    #   no source types, where Ruby's lookup stops), or `:undecided`.
    #
    # `:undecided` says the ladder answered and no one name stands behind the answer: two ancestors own the name
    # and the order of the chain is not a fact, or an RBS-only mixin's ancestry may own it. A reader that lists
    # refuses on it.
    ConstantBinding = Data.define(:name, :kind) do
      def undecided? = kind == :undecided
    end

    class ConstantBinding
      UNDECIDED = new(name: nil, kind: :undecided)
      TRACE = :rigor_reflection_constant_binding_trace
      private_constant :UNDECIDED, :TRACE

      class << self
        # The constant the reference `name` resolves to under `scope`'s lexical context, or nil where no source
        # knows it. `rooted:` is {Reflection.resolve_constant_type}'s.
        #
        # It runs {Reflection.resolve_constant_type} and reads which candidates that run found: every candidate
        # the ladder consults for the reference's last segment that some source answers ({.note}). A candidate
        # the project writes and no source types is where the ladder stops, so it is the binding whatever a lower
        # rung holds. Otherwise one name is the binding; several are `:undecided`, and so is a stop behind an
        # RBS-only mixin's ancestry.
        def resolve(name, scope: Scope.empty, rooted: false)
          found = []
          type = tracing(found) { Reflection.resolve_constant_type(name, scope: scope, rooted: rooted) }
          return UNDECIDED if found.any? { |_candidate, kind, _type| kind == :mixin_stop }

          written = found.filter_map { |candidate, kind, _type| candidate if kind == :written }.uniq
          return single(written, :written) unless written.empty?
          return type && UNDECIDED if found.empty?

          _candidate, kind, answered = found.fetch(0)
          names = found.map { |other, _kind, _type| other }.uniq
          type == answered ? single(names, kind) : UNDECIDED
        end

        # The ladder's answer for one candidate, noted for a {.resolve} run in progress on this fiber, and handed
        # back. One fiber-local read where no such run is. `Reflection.constant_type_at` passes every answer
        # through here; nothing else calls it.
        def note(candidate, kind, type)
          found = Thread.current[TRACE]
          found << [candidate, kind, type].freeze if found
          type
        end

        private

        def tracing(found)
          outer = Thread.current[TRACE]
          Thread.current[TRACE] = found
          yield
        ensure
          Thread.current[TRACE] = outer
        end

        def single(names, kind)
          names.size == 1 ? new(name: names.fetch(0), kind: kind) : UNDECIDED
        end
      end
    end
  end
end
