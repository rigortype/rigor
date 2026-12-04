# frozen_string_literal: true

module Rigor
  # {Reflection}'s answer to "which constant does this reference name", for the features that list or edit
  # declarations (#143 `textDocument/definition`, issue #3563). {.resolve_constant_type} answers the type the
  # ladder finds; {.resolve_constant_binding} runs that same ladder and answers the qualified name it found the
  # type under, so the two cannot name different constants for one spelling.
  module Reflection
    # The constant a reference resolves to.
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

    UNDECIDED_BINDING = ConstantBinding.new(name: nil, kind: :undecided)
    BINDING_TRACE = :rigor_reflection_constant_binding_trace
    private_constant :UNDECIDED_BINDING, :BINDING_TRACE

    module_function

    # The constant the reference `name` resolves to under `scope`'s lexical context, or nil where no source knows
    # it. `rooted:` is {.resolve_constant_type}'s.
    #
    # It runs {.resolve_constant_type} and reads which candidates that run found: every candidate the ladder
    # consults for the reference's last segment that some source answers. A candidate the project writes and no
    # source types is where the ladder stops, so it is the binding whatever a lower rung holds. Otherwise one name
    # is the binding; several are `:undecided`, and so is a stop behind an RBS-only mixin's ancestry.
    def resolve_constant_binding(name, scope: Scope.empty, rooted: false)
      found = []
      type = tracing_bindings(found) { resolve_constant_type(name, scope: scope, rooted: rooted) }
      return UNDECIDED_BINDING if found.any? { |_candidate, kind, _type| kind == :mixin_stop }

      written = found.filter_map { |candidate, kind, _type| candidate if kind == :written }.uniq
      return single_binding(written, :written) unless written.empty?
      return type && UNDECIDED_BINDING if found.empty?

      _candidate, kind, answered = found.first
      names = found.map { |other, _kind, _type| other }.uniq
      type == answered ? single_binding(names, kind) : UNDECIDED_BINDING
    end

    def single_binding(names, kind)
      names.size == 1 ? ConstantBinding.new(name: names.first, kind: kind) : UNDECIDED_BINDING
    end
    private_class_method :single_binding

    def tracing_bindings(found)
      outer = Thread.current[BINDING_TRACE]
      Thread.current[BINDING_TRACE] = found
      yield
    ensure
      Thread.current[BINDING_TRACE] = outer
    end
    private_class_method :tracing_bindings

    # {.constant_type_at}'s answer, noted for a {.resolve_constant_binding} run in progress on this fiber. One
    # fiber-local read where no such run is.
    def bound_constant(candidate, kind, type)
      found = Thread.current[BINDING_TRACE]
      found << [candidate, kind, type].freeze if found
      type
    end
    private_class_method :bound_constant
  end
end
