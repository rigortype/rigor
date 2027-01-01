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

      # Read when asked: `RbsLoader` loads the parser before it asks, `LibraryProbe` does not.
      def running_version(library)
        { "prism" => ::Prism::VERSION }.fetch(library)
      end

      # The repository root for `version` of `library`.
      def root_for(library, version)
        version = Gem::Version.new(version)
        _, basename = LINES.fetch(library).find { |line, _| Gem::Requirement.new(line).satisfied_by?(version) }
        Pathname(File.join(ROOT, basename)) if basename
      end

      # RBS's stdlib repository with the bundled roots behind it, less those of the `standing_down` libraries.
      def repository(standing_down = [])
        ::RBS::Repository.new.tap do |repository|
          LINES.each_key do |library|
            next if standing_down.include?(library)

            root = root_for(library, running_version(library))
            repository.add(root) if root&.directory?
          end
        end
      end

      # The covered libraries whose namespace one of `signature_files` or the `virtual_rbs` `[name, content]` pairs
      # declares something at or below. Such a copy stands down whole, so the project's declarations mean what they
      # mean without it: beside the copy, a second declaration of a constant raises `RBS::DuplicatedDeclarationError`,
      # which on rbs 3.x costs the whole environment, and a class of the project would take the members of the copy's.
      # Both inputs are in the env-cache key. {OwnRoots} is the same rule for Ruby source.
      def standing_down(signature_files, virtual_rbs)
        NAMESPACES.reject do |library, namespace|
          ::RBS::EnvironmentLoader.gem_sig_path(library, nil) ||
            !declares_under?(namespace, signature_files, virtual_rbs)
        end.keys
      end

      def declares_under?(namespace, signature_files, virtual_rbs)
        texts = signature_files.lazy.map { |file| [file, RbsLoader.read_signature_text(file)] }
        (texts + virtual_rbs.to_a).any? do |name, text|
          next false unless text&.include?(namespace)

          declared_names(RbsLoader.parse_signature_source(name, text) || [], nil).any? do |declared|
            declared == namespace || declared.start_with?("#{namespace}::")
          end
        end
      end

      def declared_names(decls, namespace)
        decls.flat_map do |decl|
          next [] unless DeferredSignaturePlan.declaration?(decl)

          name = GatedSignaturePlan.qualify(namespace, DeferredSignaturePlan.declared_name(decl))
          GatedSignaturePlan.type_declaration?(decl) ? [name, *declared_names(decl.members, name)] : [name]
        end
      end
    end
  end
end
