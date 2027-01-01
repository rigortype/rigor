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

      # library => the root's basename for the first requirement the running gem's version satisfies. Prism 1.9
      # removed `Prism.lex_ripper`, so the versions before it have a copy of their own.
      LINES = {
        "prism" => { "< 1.9" => "prism-1.8", "< 2.0" => "prism-1.9", ">= 2.0" => "prism-2" }.freeze
      }.freeze

      # library => the top-level namespace its signatures declare.
      NAMESPACES = { "prism" => "Prism" }.freeze

      module_function

      # Whether Rigor ships signatures for `library`. Needs neither `rbs` nor `prism` loaded.
      def covers?(library)
        LINES.key?(library.to_s)
      end

      # The repository root for `version` of `library`.
      def root_for(library, version)
        version = Gem::Version.new(version)
        _, basename = LINES.fetch(library).find { |line, _| Gem::Requirement.new(line).satisfied_by?(version) }
        Pathname(File.join(ROOT, basename)) if basename
      end

      # RBS's stdlib repository with the bundled roots behind it, less those of the `declared` libraries.
      def repository(declared = [])
        versions = { "prism" => ::Prism::VERSION }
        ::RBS::Repository.new.tap do |repository|
          LINES.each_key do |library|
            next if declared.include?(library)

            root = root_for(library, versions.fetch(library))
            repository.add(root) if root&.directory?
          end
        end
      end

      # The covered libraries whose namespace one of `signature_files` or the `virtual_rbs` `[name, content]` pairs
      # declares something in. Their copy stands down whole: a second declaration of a constant raises
      # `RBS::DuplicatedDeclarationError`, which on rbs 3.x costs the whole environment, and one of a method costs
      # its class. Both inputs are in the env-cache key.
      def declared_by(signature_files, virtual_rbs)
        NAMESPACES.select do |_library, namespace|
          signature_files.any? { |file| declares?(namespace, file, RbsLoader.read_signature_text(file)) } ||
            virtual_rbs.any? { |name, content| declares?(namespace, name, content) }
        end.keys
      end

      def declares?(namespace, name, text)
        return false unless text&.include?(namespace)

        (RbsLoader.parse_signature_source(name, text) || []).any? do |decl|
          decl.respond_to?(:name) && decl.name.to_s.delete_prefix("::").split("::").first == namespace
        end
      end
    end
  end
end
