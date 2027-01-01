# frozen_string_literal: true

require_relative "environment/bundled_library_signatures"
require_relative "environment/required_features"

module Rigor
  # Issue #2961 — answers what `RBS::EnvironmentLoader#has_library?(version: nil)` answers, for the
  # {ConfigAudit} library warnings. The CLI has not loaded `rbs` when that audit runs, and loading it costs
  # ~90 ms on the warm boot-slim path, so without a loaded `rbs` this probes the filesystem instead: a gem's
  # `sig/` directory, or a release-versioned directory under the bundled rbs gem's `stdlib/<name>/`
  # (`Repository::GemRBS#load!`). A probe that cannot place the rbs gem answers true: it never warns when unsure.
  module LibraryProbe
    module_function

    def predicate
      if defined?(::RBS::EnvironmentLoader)
        return lambda do |lib|
          bundled?(lib) || ::RBS::EnvironmentLoader.new.has_library?(library: lib, version: nil)
        end
      end

      stdlib = stdlib_root
      return ->(_lib) { true } if stdlib.nil?

      ->(lib) { bundled?(lib) || gem_sig_dir?(lib) || stdlib_library?(stdlib, lib) }
    end

    # Issue #4166 — Rigor ships this library's RBS, so the name is available even where the gem has no `sig/`.
    def bundled?(name)
      Environment::BundledLibrarySignatures.covers?(name)
    end

    # The names of `library_names` the environment loads: a default library, a vendored feature token, or a name
    # RBS has. The loader drops any other name (`RbsLoader.library_loader` keeps only `has_library?` ones), so it
    # covers nothing. The predicate is built only when a name needs it: building it can construct an RBS loader.
    # Callers have `Environment` loaded, which defines `DEFAULT_LIBRARIES`.
    def loadable(library_names)
      has = nil
      library_names.select do |name|
        Environment::DEFAULT_LIBRARIES.include?(name) || Environment::RequiredFeatures.feature_of_token(name) ||
          (has ||= predicate).call(name)
      end
    end

    # The `libraries:` names worth auditing: a vendored feature name (`prime`) becomes a vendored feature token
    # that the loader never asks `has_library?` about, so it is not an RBS library name to check.
    def auditable(libraries)
      Array(libraries).map(&:to_s) - Environment::RequiredFeatures::VENDORED_DIRS.keys
    end

    def stdlib_root
      dir = File.join(Gem::Specification.find_by_name("rbs").gem_dir, "stdlib")
      File.directory?(dir) ? dir : nil
    rescue Gem::LoadError
      nil
    end

    def gem_sig_dir?(name)
      File.directory?(File.join(Gem::Specification.find_by_name(name).gem_dir, "sig"))
    rescue Gem::MissingSpecError
      false
    rescue Gem::LoadError
      true
    end

    def stdlib_library?(stdlib, name)
      return false if name.include?("/") || name.include?("\0")

      Dir.children(File.join(stdlib, name)).any? do |child|
        Gem::Version.correct?(child) && !Gem::Version.create(child).prerelease?
      end
    rescue SystemCallError
      false
    end
  end
end
