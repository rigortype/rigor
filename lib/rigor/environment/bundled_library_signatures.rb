# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #4166 — the RBS of a {DEFAULT_LIBRARIES} gem that Ruby also ships as a default gem. A default gem is
    # installed without its `sig/`, and it satisfies Rigor's gemspec, so a standalone install has no RBS for the
    # library. `data/library_sigs/` holds upstream's, one RBS repository root per release line, because the lines
    # declare different surfaces. RBS asks the gem's own `sig/` before any repository, so a copy is read only when
    # the gem has none.
    module BundledLibrarySignatures
      ROOT = File.expand_path("../../../data/library_sigs", __dir__).freeze

      # library => the root's basename for each requirement on the running gem's version.
      LINES = { "prism" => { "< 2.0" => "prism-1", ">= 2.0" => "prism-2" }.freeze }.freeze

      module_function

      # Whether Rigor ships signatures for `library`. Needs neither `rbs` nor `prism` loaded.
      def covers?(library)
        LINES.key?(library.to_s)
      end

      # The repository roots for the running version of each library. `RbsLoader` loads the parser before it asks.
      def roots(versions = { "prism" => ::Prism::VERSION })
        LINES.filter_map do |library, lines|
          version = Gem::Version.new(versions.fetch(library))
          _, basename = lines.find { |requirement, _| Gem::Requirement.new(requirement).satisfied_by?(version) }
          Pathname(File.join(ROOT, basename)) if basename
        end
      end

      # RBS's stdlib repository with the bundled roots behind it.
      def repository
        ::RBS::Repository.new.tap do |repository|
          roots.each { |root| repository.add(root) if root.directory? }
        end
      end
    end
  end
end
