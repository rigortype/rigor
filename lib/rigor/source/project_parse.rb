# frozen_string_literal: true

require "prism"

module Rigor
  module Source
    # The parse of project source for a reader that holds no configuration: cross-file discovery, a re-parse of a
    # file by its text, a plugin's discoverer. Each method is `Prism`'s own with `version:` defaulting to the
    # `target_ruby` of the analysis running on this thread ({.with_target}). A reader that holds the configuration
    # may pass `version: configuration.target_ruby` to `Prism` itself.
    #
    # Issue #4123 — a parse with no `version:` reads another Ruby than the per-file parse does: the newest one on
    # prism 1.x, the running one on prism 2.x. A file valid only under the target then lost its discovery facts, and
    # other files got false `call.undefined-method` errors with nothing reported on the file itself.
    # `spec/docs/project_parse_version_spec.rb` rejects a new parse without a version.
    #
    # Whoever holds the configuration installs the target around the work it starts: `Analysis::Runner`,
    # `Analysis::WorkerSession`, `Analysis::IncrementalSession`, `Plugin::Loader`, `SigGen`, the language server, and
    # `CLI::Command#with_configuration` for the commands. Outside every one of them the target is nil, Prism's default.
    #
    # The target is a thread variable, not a fiber-local, so a parse made inside an `Enumerator` reads it. A forked
    # worker inherits it.
    module ProjectParse
      TARGET_KEY = :rigor_project_parse_target
      private_constant :TARGET_KEY

      module_function

      def parse(source, version: target_ruby, **)
        Prism.parse(source, version: version, **)
      end

      def parse_file(path, version: target_ruby, **)
        Prism.parse_file(path, version: version, **)
      end

      def parse_lex(source, version: target_ruby, **)
        Prism.parse_lex(source, version: version, **)
      end

      # The installed target, or nil.
      def target_ruby = Thread.current.thread_variable_get(TARGET_KEY)

      # Runs the block with `version` installed on this thread, and restores the previous target. A version the loaded
      # Prism does not support installs nil: the run reports it as a configuration error from its own parse, and a
      # reader that fails soft must not raise for it first.
      def with_target(version)
        previous = target_ruby
        Thread.current.thread_variable_set(TARGET_KEY, supported?(version) ? version : nil)
        yield
      ensure
        Thread.current.thread_variable_set(TARGET_KEY, previous)
      end

      def supported?(version)
        return true if version.nil? || version == target_ruby

        Prism.parse("", version: version)
        true
      rescue ArgumentError
        false
      end

      # What a cached result that parsed project source depends on beside the bytes: the parser and its target.
      def cache_identity = "#{Prism::VERSION}:#{target_ruby}"
    end
  end
end
