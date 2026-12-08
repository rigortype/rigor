# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # ADR-141 (#2542) — an inline `# @rbs use Nope::*` reaches the RBS environment as a `use` directive, and
    # `RBS::Environment#resolve_type_names` builds its import map with `Hash#fetch` on the namespace's known children
    # (`UseMap#build_map`), so a namespace no declaration lives under raises `KeyError` and takes the whole environment
    # down. Such a clause imports no name, so dropping it from a source changes no resolution. The inline sources and
    # the project's own `signature_paths:` files are rewritten; a file keeps every other directive it wrote.
    module InlineUseImports
      module_function

      # Rewrites, in place, the `sources` of `env` (rbs 4.x) whose buffer is one of `virtual_names` (the inline and
      # project buffer names). Before `resolve_type_names`, which rebuilds the environment from `sources`.
      def drop_empty_wildcards(env, virtual_names)
        return unless env.respond_to?(:sources) && defined?(::RBS::Source::RBS)

        namespaces = nil
        env.sources.map! do |source|
          next source unless source.is_a?(::RBS::Source::RBS) && virtual_names.include?(source.buffer.name.to_s)
          next source unless source.directives.any? { |directive| wildcard_use?(directive) }

          namespaces ||= known_type_namespaces(env)
          directives = source.directives.map { |directive| without_empty_wildcards(directive, namespaces) }
          ::RBS::Source::RBS.new(source.buffer, directives, source.declarations)
        end
      end

      def wildcard_use?(directive)
        directive.is_a?(::RBS::AST::Directives::Use) &&
          directive.clauses.any?(::RBS::AST::Directives::Use::WildcardClause)
      end

      # The namespaces `UseMap::Table#compute_children` gives children: those of every class, module, alias and
      # interface name the env declares.
      def known_type_namespaces(env)
        [env.class_decls, env.class_alias_decls, env.type_alias_decls, env.interface_decls]
          .flat_map(&:keys).filter_map { |name| name.namespace unless name.namespace.empty? }.to_set
      end

      def without_empty_wildcards(directive, namespaces)
        return directive unless wildcard_use?(directive)

        clauses = directive.clauses.reject do |clause|
          clause.is_a?(::RBS::AST::Directives::Use::WildcardClause) &&
            !namespaces.include?(clause.namespace.absolute!)
        end
        ::RBS::AST::Directives::Use.new(clauses: clauses, location: directive.location)
      end
    end
  end
end
