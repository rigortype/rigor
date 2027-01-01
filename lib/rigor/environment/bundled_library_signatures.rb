# frozen_string_literal: true

require_relative "../rooted_glob"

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

      # The covered libraries whose copy one of `signature_files` or the `virtual_rbs` `[name, content]` pairs
      # collides with ({.collides?}). Such a copy stands down whole: a second declaration of a constant raises
      # `RBS::DuplicatedDeclarationError`, which on rbs 3.x costs the whole environment, and one of a method costs
      # its class. A signature that only adds to the namespace keeps the copy. Both inputs are in the env-cache key.
      def standing_down(signature_files, virtual_rbs)
        NAMESPACES.select do |library, namespace|
          next false if ::RBS::EnvironmentLoader.gem_sig_path(library, nil)

          theirs = declarations_naming(namespace, signature_files, virtual_rbs)
          next false if theirs.empty?

          copy = copy_declarations(library)
          theirs.any? { |name, decls| decls.any? { |decl| collides?(decl, copy.fetch(name, [])) } }
        end.keys
      end

      # `{qualified name => [declaration]}` of what the build's own signatures declare at or below `namespace`.
      def declarations_naming(namespace, signature_files, virtual_rbs)
        texts = signature_files.map { |file| [file, RbsLoader.read_signature_text(file)] } + virtual_rbs.to_a
        index = {}
        texts.each do |name, text|
          next unless text&.include?(namespace)

          index_declarations(RbsLoader.parse_signature_source(name, text) || [], nil, index)
        end
        index.select { |name, _| name == namespace || name.start_with?("#{namespace}::") }
      end

      def copy_declarations(library)
        root = root_for(library, running_version(library))
        RootedGlob.glob(root, "**/*.rbs").sort.each_with_object({}) do |file, index|
          index_declarations(RbsLoader.parse_signature_source(file, RbsLoader.read_signature_text(file)) || [], nil,
                             index)
        end
      end

      def index_declarations(decls, namespace, index)
        decls.each do |decl|
          next unless DeferredSignaturePlan.declaration?(decl)

          name = GatedSignaturePlan.qualify(namespace, DeferredSignaturePlan.declared_name(decl))
          (index[name] ||= []) << decl
          index_declarations(decl.members, name, index) if GatedSignaturePlan.type_declaration?(decl)
        end
      end

      # Whether `decl` and the copy's `others` of the same name cannot load together. Two bodies of one class or
      # module can, unless their headers disagree or both declare a member; anything else declared twice cannot.
      def collides?(decl, others)
        return false if others.empty?
        return true unless GatedSignaturePlan.type_declaration?(decl)
        return true if GatedSignaturePlan.header_conflict?(decl, others) || superclass_conflict?(decl, others)

        taken = others.flat_map { |other| other.members.flat_map { |member| RbsLoader.member_keys(member) } }.to_set
        decl.members.any? do |member|
          next false if member.is_a?(::RBS::AST::Members::MethodDefinition) && member.overloading?

          RbsLoader.member_keys(member).any? { |key| taken.include?(key) }
        end
      end

      # Two superclasses written differently, a relative and a qualified spelling of one name excepted.
      def superclass_conflict?(decl, others)
        return false unless decl.is_a?(::RBS::AST::Declarations::Class) && decl.super_class

        own = decl.super_class.name.to_s.delete_prefix("::")
        others.any? do |other|
          next false unless other.super_class

          theirs = other.super_class.name.to_s.delete_prefix("::")
          !"::#{own}".end_with?("::#{theirs}") && !"::#{theirs}".end_with?("::#{own}")
        end
      end
    end
  end
end
