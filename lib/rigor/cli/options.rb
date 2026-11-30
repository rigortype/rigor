# frozen_string_literal: true

require_relative "../analysis/buffer_binding"
require_relative "../configuration_error"

module Rigor
  class CLI
    # Shared option plumbing for the subcommands.
    #
    # Today it owns the editor-mode surface that `rigor check` and `rigor type-of` both expose: the `--tmp-file` /
    # `--instead-of` flag pair and the buffer-binding resolution that validates it. That resolution used to be copied
    # verbatim into both `Rigor::CLI` and `TypeOfCommand`, so a fix to one (the paired-flag check, the readability
    # check, the error wording) could silently miss the other. Centralising it keeps the two editor-mode entry points in
    # lockstep. It also owns the `--config` check (#1992), so every command and the MCP tools that pass `--config`
    # read the same rule.
    module Options
      module_function

      # The formats `parser` accepts for `--format`, or nil when {.add_format} did not define the switch. A
      # block-validated switch carries no list of its own, so {.add_format} leaves it on the parser for the CLI
      # catalogue (ADR-126 WD3) to read.
      def accepted_formats(parser)
        parser.instance_variable_get(:@rigor_accepted_formats)
      end

      # Defines the standard `--config=PATH` flag on `parser`, writing the path into `options[:config]`. Used by every
      # subcommand that loads a `.rigor.yml`; the few whose `--config` help text is intentionally bespoke (`diff`,
      # `mcp`, `show-bleedingedge`) keep their own `parser.on` and call {.config_path} for the same check.
      def add_config(parser, options)
        parser.on("--config=PATH", "Path to the Rigor configuration file") do |value|
          options[:config] = config_path(value)
        end
      end

      # Defines `--format=FORMAT` restricted to `formats`, so an unsupported value is an `OptionParser::InvalidArgument`
      # raised while the options are parsed (#2502). A check left to the renderer ran the whole analysis first, and a
      # renderer that read only `format == "json"` printed text for any other value. The match is exact: an
      # OptionParser enum would also complete a prefix (`--format=j`), which then turns ambiguous the day a second
      # format shares it. The renderers' own "unsupported format" branches remain as a guard against internal drift.
      def add_format(parser, options, description, formats: %w[text json])
        parser.instance_variable_set(:@rigor_accepted_formats, formats.dup.freeze)
        parser.on("--format=FORMAT", description) do |value|
          raise OptionParser::InvalidArgument, value unless formats.include?(value)

          options[:format] = value
        end
      end

      # The `--config` value, checked where the flag is read (#1992). A named file that is not there is an error, not
      # a request for the defaults: the run would otherwise analyse under a configuration the caller did not ask for,
      # and an MCP caller would get a result for it with no sign anything was missing. Auto-discovery, with no
      # `--config` given, is not affected.
      def config_path(value)
        # A shell can pass bytes that are not UTF-8 (`--config=$'\xffx'`), which `strip` raises on (#3432).
        raise ConfigurationError, "config file not found: #{value.inspect}" unless value.valid_encoding?
        raise ConfigurationError, "empty config path" if value.strip.empty?
        # Only an MCP `config` argument can carry a NUL, which `File.directory?` raises on (#3413).
        raise ConfigurationError, "config file not found: #{value.inspect}" if value.include?("\0")
        raise ConfigurationError, "config path is a directory: #{value}" if File.directory?(value)
        raise ConfigurationError, "config file not found: #{value}" unless File.exist?(value)
        raise ConfigurationError, "config file not readable: #{value}" unless File.readable?(value)

        value
      end

      # Defines the `--tmp-file` / `--instead-of` editor-mode flag pair on `parser`, writing into `options`.
      def add_editor_mode(parser, options)
        parser.on("--tmp-file=PATH",
                  "Editor mode: read source bytes from PATH instead of --instead-of (paired)") do |value|
          note_repeated_editor_flag(options, :tmp_file, "--tmp-file")
          options[:tmp_file] = value
        end
        parser.on("--instead-of=PATH",
                  "Editor mode: the logical project path the buffer represents (paired with --tmp-file)") do |value|
          note_repeated_editor_flag(options, :instead_of, "--instead-of")
          options[:instead_of] = value
        end
      end

      # Issue #2233 — editor mode binds one buffer per run, so a second `--tmp-file` or `--instead-of` cannot be
      # honoured beside the first. Overwriting it dropped the first pair with no message; the repeat is recorded here
      # and rejected by {resolve_buffer_binding} as a usage error instead.
      def note_repeated_editor_flag(options, key, flag)
        return if options[key].nil?

        (options[:repeated_editor_flags] ||= []) << flag
      end

      # Resolves the editor-mode buffer binding from parsed `options`: returns nil when neither editor-mode flag is set,
      # a `Analysis::BufferBinding` when the pair is valid, or `:usage_error` (after writing the reason to `err`) when
      # a flag is repeated, the flags are unpaired, or the temp file is unreadable.
      def resolve_buffer_binding(options, err:)
        tmp = options[:tmp_file]
        instead = options[:instead_of]
        return nil if tmp.nil? && instead.nil?

        repeated = Array(options[:repeated_editor_flags])
        unless repeated.empty?
          err.puts("#{repeated.join(' and ')} given more than once; editor mode takes one buffer per run " \
                   "(a single --tmp-file / --instead-of pair)")
          return :usage_error
        end

        if tmp.nil? || instead.nil?
          err.puts("--tmp-file and --instead-of must appear together")
          return :usage_error
        end

        unless File.file?(tmp)
          err.puts("--tmp-file #{tmp.inspect}: no such file or not readable")
          return :usage_error
        end

        Analysis::BufferBinding.new(logical_path: instead, physical_path: tmp)
      end
    end
  end
end
