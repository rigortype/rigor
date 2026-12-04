# frozen_string_literal: true

module Rigor
  module Reflection
    # #143 S3 (issue #3563) — the constant a reference resolves to, for the features that list or edit declarations
    # (`textDocument/definition`). {Reflection.resolve_constant_type} answers the type the constant ladder finds;
    # {.resolve} answers the qualified name that type was found under, and holds its answer to the ladder's: a
    # name stands only where asking for it alone gives the type the ladder gave.
    #
    # - `name` — the qualified name the ladder answered under, as the discovery tables key it; nil for
    #   `:undecided`.
    # - `kind` — which source answers for the name: `:class` (the class registry: a class or module RBS or the
    #   registry knows), `:project_class` (a class or module only the project's source declares), `:value` (a
    #   constant the project writes), `:rbs_constant` (a constant RBS declares), `:written` (a constant the
    #   project writes that no source types, where Ruby's lookup stops), or `:undecided`.
    #
    # `:undecided` says the ladder answered and no one name here stands behind the answer: it answered through a
    # rung this read does not walk (a path's tail under an ancestor of its head, the breadth-first order of a
    # chain that did not settle), or stopped behind an RBS-only mixin whose ancestry may own the name. A reader
    # that lists refuses on it.
    ConstantBinding = Data.define(:name, :kind) do
      def undecided? = kind == :undecided
    end

    class ConstantBinding
      UNDECIDED = new(name: nil, kind: :undecided)
      private_constant :UNDECIDED

      class << self
        # The constant the reference `name` resolves to under `scope`'s lexical context, or nil where no source
        # knows it. `rooted:` is {Reflection.resolve_constant_type}'s.
        #
        # It asks the ladder for the type, then walks the names Ruby's lookup spells, in its order: the name under
        # each entry of `Module.nesting`, under each project ancestor of the innermost one, then alone. The first
        # of them some source knows is the binding when the ladder, asked for that name alone, answers the type
        # it answered for the reference; otherwise the answer is `:undecided`. A name the project writes that no
        # source types is where the ladder stops, so it is the binding whatever the ladder answered.
        def resolve(name, scope: Scope.empty, rooted: false)
          name = name.to_s
          type = Reflection.resolve_constant_type(name, scope: scope, rooted: rooted)
          shadows = scope.shadowing_constant_names(name)
          spellings(name, scope, rooted).each do |candidate|
            kind = source_of(candidate, scope, shadows)
            return held(candidate, kind, type, scope) if kind
          end
          type && UNDECIDED
        end

        private

        def held(candidate, kind, type, scope)
          return new(name: candidate, kind: kind) if kind == :written

          alone = Reflection.resolve_constant_type(candidate, scope: scope, rooted: true)
          alone == type ? new(name: candidate, kind: kind) : UNDECIDED
        end

        # The names the reference can stand for, in the order Ruby's lookup reads them.
        def spellings(name, scope, rooted)
          return [name] if rooted

          nesting = Reflection.lexical_nesting_chain(scope)
          innermost, = nesting
          ancestors = innermost ? Scope::ResolutionChain.for(scope, innermost, :instance, :constants).entries : []
          (nesting + ancestors.filter_map(&:name)).uniq.map { |owner| "#{owner}::#{name}" } << name
        end

        # Which source answers for one name, in the ladder's own precedence, or nil.
        def source_of(candidate, scope, shadows)
          environment = scope.environment
          return :class if environment.singleton_for_name(candidate)
          return :project_class if Reflection.discovered_class?(candidate, scope: scope)

          # `constant_type_for` answers the project's value ahead of the one RBS declares.
          declared = environment.constant_for_name(candidate)
          value = Reflection.constant_type_for(candidate, scope: scope)
          return :value if value && !value.equal?(declared)
          return :rbs_constant if declared

          :written if shadows.include?(candidate)
        end
      end
    end
  end
end
