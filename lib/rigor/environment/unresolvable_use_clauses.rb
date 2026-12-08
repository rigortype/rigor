# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # #3828 — a `use Nope::*` in a project `sig/` file whose namespace no declaration lives under. The clause is
    # dropped from the file's source before `resolve_type_names` ({InlineUseImports.drop_empty_wildcards}), so the
    # file's other declarations and every other file still load. This module finds the dropped clauses again from the
    # built env and the files, so the loader names them once per run. Being derived from the env, a cache HIT warns
    # with the same list.
    module UnresolvableUseClauses
      module_function

      # Warns once, through Kernel#warn, naming each clause the build dropped from a project file. Called once per
      # loader, from {RbsLoader#env}, after the env is built or read from the cache.
      def warn_dropped(env, signature_paths, collection_paths)
        dropped = dropped_clauses(env, RbsLoader.project_sig_files(signature_paths, collection_paths))
        return if dropped.empty?

        warn(
          "rigor: ignored #{dropped.size} `use` clause(s) under `signature_paths:` whose namespace no declaration " \
          "defines, so each imports nothing (the rest of the file loads). Remove the clause, or declare the " \
          "namespace, to restore name resolution:\n#{WarningLines.bullets(dropped).join("\n")}"
        )
      end

      # @return [Array<String>] one `path:line: use Namespace::*` note per dropped clause, sorted by file.
      def dropped_clauses(env, project_files)
        namespaces = InlineUseImports.known_type_namespaces(env)
        project_files.sort.flat_map do |file|
          parsed = RbsLoader.parse_signature_file(file)
          next [] unless parsed

          parsed[1].select { |directive| InlineUseImports.wildcard_use?(directive) }.flat_map do |directive|
            directive.clauses.filter_map do |clause|
              next unless clause.is_a?(::RBS::AST::Directives::Use::WildcardClause)
              next if namespaces.include?(clause.namespace.absolute!)

              "#{file}:#{directive.location.start_line}: use #{clause.namespace}*"
            end
          end
        end
      end
    end
  end
end
