# frozen_string_literal: true

require_relative "../../configuration"
require_relative "../../analysis/path_expansion"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S4 (issue #3564) — the project's Ruby files the fold does not read, as text: every `.rb` file under the
      # configuration file's directory and under the configured test roots (`test_paths:`, or the `spec/` and
      # `test/` directories found there), less the built-in exclusions (`vendor/bundle`, `.bundle`,
      # `node_modules`). A test file, a migration or a vendored library may subclass a project class and override
      # a method its code calls on `self`, and the tables hold no such class, so where a lane widens an answer by
      # the project's subclasses and includers it asks {#mentions?} too, and refuses on a yes. Falsifier F-11 found
      # three wrong locations on Liquid this way (`Tag#parse`, `Tag#render` and `Drop#liquid_method_missing`, each
      # overridden by a test class).
      #
      # The test is text, not discovery: a file that spells the method's name and one of the classes' names. It
      # reads more files than a subclass needs, never fewer, but for a name the file builds at run time.
      class OutsideTexts
        # @param fold_paths — the paths the fold reads, which the tables already hold.
        def initialize(configuration:, files:, fold_paths:)
          @configuration = configuration
          @files = files
          @fold_paths = fold_paths
        end

        # Whether a project file the fold does not read spells `name` (a setter as its attribute) and the last
        # segment of one of `class_names`, or cannot be read.
        def mentions?(name, class_names)
          spelled = name_pattern(name)
          named = Regexp.union(class_names.map { |class_name| /\b#{Regexp.escape(class_name.split('::').last)}\b/ })
          paths.any? do |path|
            text = @files.bytes_of(path)
            next true if text.nil?

            text = text.scrub unless text.valid_encoding?
            text.match?(spelled) && text.match?(named)
          end
        end

        private

        def name_pattern(name)
          word = name.to_s.delete_suffix("=")
          return Regexp.new(Regexp.escape(word)) unless word.match?(/\A\w+[?!]?\z/)

          /(?<![\w@$])#{Regexp.escape(word)}(?!\w)/
        end

        def paths
          @paths ||= begin
            read = @fold_paths.to_set { |path| File.expand_path(path) }
            base = @configuration.exclude_base
            roots = [base, *@configuration.resolved_test_paths(root: base)].select { |root| File.directory?(root) }
            found = roots.flat_map do |root|
              Analysis::PathExpansion.directory_files(root, Configuration::BUILTIN_EXCLUDES, base: root)
            end
            found.map { |path| File.expand_path(path) }.uniq.reject { |path| read.include?(path) }.freeze
          end
        end
      end
    end
  end
end
