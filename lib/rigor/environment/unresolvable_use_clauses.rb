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

      # Returns `env` without each project file whose `use` clauses name an undeclared namespace. Quarantining a file
      # can orphan a reader of its namespace (`use Alpha::*` where `Alpha` lived only in the quarantined file), so the
      # namespaces are recomputed after each unload until nothing is orphaned. Virtual (inline) sources are dropped
      # after the last unload. `RBS::Environment#unload` builds a new environment, so the caller takes the result.
      # Called before `resolve_type_names` and before the stub synthesis.
      def prepare(env, virtual_names, project_names)
        loop do
          culprits = orphaned_project_buffers(env, project_names)
          break if culprits.empty? || !env.respond_to?(:unload)

          unloaded = unload_progress(env, culprits)
          break if unloaded.nil?

          env = unloaded
        end
        InlineUseImports.drop_empty_wildcards(env, virtual_names)
        env
      end

      # The resolve-time backstop (ADR-5). A `KeyError` from RBS's `UseMap` that the prepare pass did not catch is
      # recovered by unloading every virtual or project source that still holds a wildcard `use`, which leaves no
      # wildcard to resolve, so the run continues. Any other error, and a `KeyError` raised elsewhere, propagates.
      # Only the `UseMap` failure is narrowed on: a blanket rescue would hide an unrelated bug.
      def recover(env, error, virtual_names:, project_names:)
        unless error.is_a?(KeyError)
          return RbsLoader.unload_duplicated_declaration_culprits(env, error, virtual_names: virtual_names,
                                                                              project_names: project_names)
        end
        raise error unless use_map_failure?(error)

        buffers = env.sources.filter_map do |source|
          name = source.buffer.name.to_s
          next unless source.is_a?(::RBS::Source::RBS) && (virtual_names.include?(name) || project_names.include?(name))
          next unless source.directives.any? { |directive| InlineUseImports.wildcard_use?(directive) }

          source.buffer
        end
        raise ::RBS::BaseError, "RBS use map failed with no wildcard source to quarantine" if buffers.empty?

        unloaded = unload_progress(env, buffers)
        raise ::RBS::BaseError, "RBS use map failed and unloading its wildcard sources removed nothing" if unloaded.nil?

        unloaded
      end

      # `env` without `buffers`, or nil when the unload removes no source. Unloading by the `Buffer` (not its name)
      # matches the source whatever its name's type (a Pathname name is never matched by a String), and the nil
      # return bounds the loops that call it: a pass that removes nothing ends them.
      def unload_progress(env, buffers)
        before = env.sources.size
        unloaded = env.unload(buffers)
        unloaded.sources.size < before ? unloaded : nil
      end

      def use_map_failure?(error)
        error.backtrace_locations&.first&.path.to_s.end_with?("rbs/environment/use_map.rb")
      end

      # The `Buffer`s of the project sources that hold an unresolvable wildcard `use`. Returned as buffers, not names,
      # because {RBS::Environment#unload} matches by exact name.
      def orphaned_project_buffers(env, project_names)
        return [] unless env.respond_to?(:sources)

        namespaces = InlineUseImports.known_type_namespaces(env)
        env.sources.filter_map do |source|
          next unless source.is_a?(::RBS::Source::RBS) && project_names.include?(source.buffer.name.to_s)
          next unless source.directives.any? { |directive| unresolvable?(directive, namespaces) }

          source.buffer
        end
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
