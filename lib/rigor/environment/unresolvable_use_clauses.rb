# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # #3828 — a project `sig/` file holding a `use Nope::*` whose namespace no declaration lives under. RBS raises
    # `KeyError` for it in `resolve_type_names`, which took the whole environment down. The file is quarantined
    # whole, as an unparseable file is: its names fall back to `Dynamic` and the rest of the env still loads (ADR-5).
    # Dropping only the clause was refused: with it gone, the file's bare names bind to same-named top-level types
    # (`def q: () -> Queue` reads as `Thread::Queue`), which is a false positive.
    module UnresolvableUseClauses
      module_function

      # Returns `env`, without each project file whose `use` clauses name an undeclared namespace: `unload` builds a
      # new environment, so the caller takes the result. Called before `resolve_type_names` and before the stub
      # synthesis, so the namespaces it checks are the declared ones.
      def prepare(env, virtual_names, project_names)
        InlineUseImports.drop_empty_wildcards(env, virtual_names)
        return env unless env.respond_to?(:sources) && env.respond_to?(:unload)

        namespaces = InlineUseImports.known_type_namespaces(env)
        culprits = env.sources.filter_map do |source|
          name = source.buffer.name.to_s
          next unless source.is_a?(::RBS::Source::RBS) && project_names.include?(name)
          next unless source.directives.any? { |directive| unresolvable?(directive, namespaces) }

          name
        end
        culprits.empty? ? env : env.unload(culprits)
      end

      # The note the quarantine banner prints for an absent project file that holds an unresolvable `use`, or nil. It
      # reads the built env, so a cache HIT names the same reason. A `use` whose namespace a later stub makes known
      # gets no reason here and keeps the generic note.
      def note(env, file)
        parsed = RbsLoader.parse_signature_file(file)
        return unless parsed

        namespaces = InlineUseImports.known_type_namespaces(env)
        clauses = parsed[1].flat_map do |directive|
          next [] unless InlineUseImports.wildcard_use?(directive)

          directive.clauses.select { |clause| unresolvable_clause?(clause, namespaces) }
        end
        return if clauses.empty?

        names = clauses.map { |clause| "#{clause.namespace}*" }.join(", ")
        "use #{names} names a namespace no declaration lives under; RBS cannot resolve it, so the file is " \
          "quarantined whole"
      end

      def unresolvable?(directive, namespaces)
        InlineUseImports.wildcard_use?(directive) &&
          directive.clauses.any? { |clause| unresolvable_clause?(clause, namespaces) }
      end

      def unresolvable_clause?(clause, namespaces)
        clause.is_a?(::RBS::AST::Directives::Use::WildcardClause) && !namespaces.include?(clause.namespace.absolute!)
      end
    end
  end
end
