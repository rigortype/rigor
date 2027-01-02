# frozen_string_literal: true

require_relative "../rooted_glob"
require_relative "../analysis/path_expansion"

module Rigor
  class CLI
    # Base class for the `rigor <subcommand>` command objects.
    #
    # Every subcommand captured the same invariant wiring — the argument vector plus the output and error streams — in
    # an identical `initialize(argv:, out:, err:)`, and defaulted the streams inconsistently (some to `$stdout` /
    # `$stderr`, most not at all). Centralising it here gives one consistent shape and lets a test instantiate a command
    # with just `argv:` (the streams default so a spec can pass a `StringIO` for one and ignore the other).
    #
    # Subclasses read the `@argv` / `@out` / `@err` ivars directly.
    class Command
      def initialize(argv:, out: $stdout, err: $stderr)
        @argv = argv
        @out = out
        @err = err
      end

      private

      # Loads the configuration at `path` and runs the block with it, with its `target_ruby` as the version every parse
      # of project source reads ({Source::ProjectParse}). For a command that reads sources outside
      # {Analysis::Runner}, which installs the target for its own run, and for one whose answer or written file comes
      # from a run without being its diagnostics (`effects`, `baseline`): such a run reads no file and the command
      # would report or record that as the project. A `target_ruby` Prism does not support is the configuration error
      # `rigor check` gives, on stderr, and exit status 1 without running the block.
      def with_configuration(path)
        configuration = Configuration.load(path)
        refused = refuse_unsupported_target(configuration)
        return refused if refused

        Source::ProjectParse.with_target(configuration.target_ruby) { yield configuration }
      end

      # The refusal {#with_configuration} makes, for a command that loads its configuration itself: nil when Prism
      # supports the `target_ruby`, else exit status 1 after the configuration error on stderr.
      def refuse_unsupported_target(configuration)
        require_relative "../source/project_parse"
        return nil if Source::ProjectParse.supported?(configuration.target_ruby)

        require_relative "../analysis/runner"
        @err.puts(Analysis::Runner.target_ruby_diagnostic(configuration).to_s)
        1
      end

      # Expands `args` (a mix of files and directories) into a unique list of `.rb` paths, recursing into directories.
      # Returns nil — after writing `<command_name>: not a file or directory: <arg>` to `@err` — on the first arg that
      # is neither. Shared by the path-walking commands (`type-scan`, `coverage`).
      def collect_paths(args, command_name:)
        paths = []
        args.each do |arg|
          if File.directory?(arg)
            paths.concat(RootedGlob.glob(arg, "**/*.rb"))
          elsif File.file?(arg)
            paths << arg
          else
            @err.puts("#{command_name}: not a file or directory: #{arg}")
            return nil
          end
        end
        paths.uniq
      end

      # #2206 — the `.rb` paths `args` names, with a path that is neither a directory nor a `.rb` file reported the way
      # `rigor check` reports it ({Analysis::PathExpansion.diagnostics}): a warning beside files that will be read, an
      # error when nothing will be. Directory arguments apply `configuration.exclude_patterns` against
      # `configuration.exclude_base` (explicit `.rb` file arguments stay verbatim, matching `rigor check`). The
      # diagnostics go to stderr. Returns nil when one is an error, so the caller exits.
      def collect_paths_reporting(args, configuration:)
        bad = Analysis::PathExpansion.unusable(args)
        files = Analysis::PathExpansion.ruby_files(args, configuration.exclude_patterns,
                                                   base: configuration.exclude_base)
        diagnostics = Analysis::PathExpansion.diagnostics(bad, any_files: files.any?)
        diagnostics.each { |diagnostic| @err.puts(diagnostic.to_s) }
        return nil if diagnostics.any?(&:error?)

        files.uniq
      end
    end
  end
end
