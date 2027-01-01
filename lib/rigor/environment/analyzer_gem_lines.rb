# frozen_string_literal: true

require_relative "bundled_library_signatures"

module Rigor
  class Environment
    # Issue #4110 — the gems whose RBS Rigor loads from the copy it runs on, and the check that tells when the
    # project's lockfile puts one of them on another release line.
    #
    # `prism` and `rbs` load through {DEFAULT_LIBRARIES}. Their signatures are the ones shipped with the copy of each
    # gem the ANALYZER runs on, and the project's bundle copy is skipped ({BundleSigDiscovery::SKIPPED_GEMS_BY_DEFAULT})
    # so the two never double-declare. That is right while both copies are on one release line. Across a major the
    # API differs (prism 2.x adds `ParseResult#continuable?` and drops `ParseResult#attach_comments!`), and judging
    # the project's calls against the analyzer's RBS reports `call.undefined-method` on correct code. Issue #4166 —
    # the same holds between two lines that {BundledLibrarySignatures} keeps separate copies for (prism 1.9 adds
    # `Node#find` and drops `Prism.lex_ripper`).
    #
    # The libraries stay loaded: other signatures name their types (the `rbs` gem's own `sig/`, a project
    # `Prism::Visitor` subclass, a bundled gem's `sig/`), and the `rbs` library carries the `Gem` / `Bundler` shims.
    # Instead, a receiver in the mismatched gem's own namespace ({NAMESPACES}) is an unbounded surface for the check
    # rules (`Analysis::CheckRules::ReceiverPredicates#analyzer_gem_line_mismatch?`), a project class with an RBS
    # ancestor there declines `call.undefined-method` (`#analyzer_gem_line_ancestor?`), and no signature declared in
    # the namespace decides arity or argument types (ADR-5). Return types still follow the analyzer's release line.
    module AnalyzerGemLines
      # Gem name → the top-level constant its API lives under.
      NAMESPACES = { "prism" => "Prism", "rbs" => "RBS" }.freeze

      # Gem name → `[Prism, ::Prism, Prism::, ::Prism::]`, the spellings {.gem_for} compares against.
      NAMESPACE_SPELLINGS = NAMESPACES.transform_values do |namespace|
        [namespace, "::#{namespace}", "#{namespace}::", "::#{namespace}::"].map(&:freeze).freeze
      end.freeze
      private_constant :NAMESPACE_SPELLINGS

      # Gem name → the version of the gem this process runs on. Both gems are loaded by the time an environment is
      # built (the parser and the RBS loader), so the constants are read, not `Gem.loaded_specs`, which a non-main
      # Ractor may not touch.
      def self.running_versions
        {
          "prism" => defined?(::Prism::VERSION) ? ::Prism::VERSION : nil,
          "rbs" => defined?(::RBS::VERSION) ? ::RBS::VERSION : nil
        }
      end

      # The gem names among `prism` / `rbs` whose locked version in `locked_gems` (a {LockfileResolver.locked_gems}
      # map) has a different major than `running` reports, or reads another bundled copy. A gem the lockfile does not
      # lock, or whose version either side cannot parse, is not listed.
      def self.mismatched(locked_gems, running: running_versions)
        return [] if locked_gems.nil? || locked_gems.empty?

        running.filter_map do |name, version|
          locked = locked_gems[name]
          next unless locked && version

          locked_major = major(locked.version)
          running_major = major(version)
          next unless locked_major && running_major

          name if locked_major != running_major || other_copy?(name, locked.version, version)
        end
      end

      # Whether Rigor bundles RBS for `name` and the two versions read different copies of it.
      def self.other_copy?(name, locked, running)
        return false unless BundledLibrarySignatures.covers?(name)

        roots = [locked, running].map { |version| BundledLibrarySignatures.root_for(name, version.to_s) }
        roots.uniq.size > 1
      rescue ArgumentError
        false
      end
      private_class_method :other_copy?

      # The gem whose namespace `class_name` (`Prism`, `Prism::ParseResult`, `::RBS::Buffer`) lies in, or nil.
      # Asked for every checked call, so it allocates nothing.
      def self.gem_for(class_name)
        name = class_name.to_s
        NAMESPACE_SPELLINGS.each do |gem_name, (bare, rooted, prefix, rooted_prefix)|
          return gem_name if name == bare || name == rooted || name.start_with?(prefix, rooted_prefix)
        end
        nil
      end

      def self.major(version)
        Integer(version.to_s[/\A\d+/], exception: false)
      end
      private_class_method :major
    end
  end
end
