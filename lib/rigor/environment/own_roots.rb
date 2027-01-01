# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #4166 — the projects that open the namespace of a library whose RBS Rigor bundles
    # ({BundledLibrarySignatures}). `class Prism` in the project's own source is the project's class, and the bundled
    # RBS says nothing about it, so the copy is left out of that project's environment.
    #
    # {RequiredFeatures.scan_source} reports an opened root as the feature `rigor-own-root:<library>`, which reaches
    # every cache key, worker and fingerprint that a required feature reaches. A leaf file, like `required_features.rb`.
    module OwnRoots
      # Root constant => the library.
      ROOTS = { "Prism" => "prism" }.freeze

      FEATURE_PREFIX = "rigor-own-root:"

      # `class Prism`, `module ::Prism`, `Prism = …` or `Prism ||= …` at the start of a line, and not
      # `class Prism::Mine`, which names the library's. Textual: a nested `module App; class Prism` counts too, and a
      # root opened by `const_set`, outside `paths:`, by a multiple assignment, after a `;`, or on the first line of
      # a file behind a byte order mark does not (issue #4545).
      OPENED = begin
        root = "(#{ROOTS.keys.join('|')})"
        /^[ \t]*(?:(?:class|module)[ \t]+(?:::)?#{root}\b(?![ \t]*::)|(?:::)?#{root}[ \t]*(?:\|\|)?=(?![=~>]))/
      end
      private_constant :OPENED

      module_function

      # @return the features of the roots `source` opens.
      def features_of(source)
        return [] unless ROOTS.each_key.any? { |root| source.include?(root) }

        opened = source.b.scan(OPENED).flatten
        ROOTS.filter_map { |root, library| "#{FEATURE_PREFIX}#{library}".freeze if opened.include?(root) }
      end

      def feature?(name)
        name.start_with?(FEATURE_PREFIX)
      end

      # The library tokens for the roots among `features`. Apart from {RequiredFeatures.tokens}, which also answers
      # whether a run activates a gated vendored directory.
      def tokens(features)
        Array(features).select { |feature| feature?(feature) }.sort.map { |feature| RequiredFeatures.token(feature) }
      end

      # The libraries whose root a token in `library_names` says the project opens.
      def libraries(library_names)
        prefix = RequiredFeatures.token(FEATURE_PREFIX)
        library_names.map(&:to_s).select { |name| name.start_with?(prefix) }.map { |name| name.delete_prefix(prefix) }
      end
    end
  end
end
