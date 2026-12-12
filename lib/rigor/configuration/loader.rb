# frozen_string_literal: true

require "yaml"

require_relative "../config_path"
require_relative "../configuration_error"
require_relative "../inline_rbs_reader"
require_relative "defaults"

module Rigor
  class Configuration
    # The class-level loader behind `Configuration.load`: file discovery, `includes:` resolution, the per-file path
    # resolution and the YAML read. `Configuration` keeps `load`, `discover`, `load_with_includes`,
    # `autowire_default_plugins`, `rbs_inline_plugin_entry?` and `rbs_inline_library_resolvable?` as one-line
    # delegates to the methods of the same name here; the rest are this module's own.
    #
    # It calls back into `Configuration` for exactly four things: `Configuration.new` and the two `with_*` siblings
    # {load} chains on the result, and `Configuration.rbs_inline_library_resolvable?`, which the auto-wire gate asks
    # through `Configuration` so a spec that stubs the probe there reaches it.
    module Loader
      # Top-level keys whose values are file/directory paths that MUST be resolved relative to the config
      # file's directory. `exclude:` is intentionally NOT in this list — its entries are glob patterns
      # (`**/vendor/**`), not paths.
      PATH_KEYS = %w[paths signature_paths test_paths pre_eval].freeze
      private_constant :PATH_KEYS

      # The single-path sibling of {PATH_KEYS}: resolved the same way, but kept a String rather than wrapped in an
      # Array.
      SCALAR_PATH_KEYS = %w[core_root].freeze
      private_constant :SCALAR_PATH_KEYS

      # ADR-93 WD2 — the one bundled plugin default-wired without a `plugins:` entry. `rigor-rbs-inline` is the
      # gem; `rbs-inline` is its manifest id (the loader raises on a duplicate id, so both forms count as
      # "already listed").
      AUTOWIRED_RBS_INLINE_GEM = "rigor-rbs-inline"
      AUTOWIRED_RBS_INLINE_ID = "rbs-inline"

      # Loads a configuration file.
      #
      # `path == nil` triggers auto-discovery against {DISCOVERY_ORDER}. The first present file in that list is
      # loaded; if none exist the built-in {DEFAULTS} are used.
      #
      # When a path is supplied (whether by auto-discovery or by the caller) the YAML body is processed for
      # `includes:` recursively, and every relative path inside path-bearing keys (`paths:`,
      # `signature_paths:`, `plugins_io.allowed_paths:`, `includes:`) is resolved against THAT file's
      # directory. The resolution is per-file: an included file's relative paths resolve against the included
      # file's directory, not the top-level file. Path resolution mirrors
      # [PHPStan](https://phpstan.org/config-reference#paths).
      def self.load(path = nil)
        resolved = path || discover
        loaded = resolved && File.exist?(resolved) ? resolved : nil
        if loaded.nil?
          data = Defaults::DEFAULTS
          effects_key_present = false
          target_ruby_key_present = false
        else
          # ADR-103 WD15 — captured from the RAW, pre-`DEFAULTS.merge` file (+ its `includes:` chain) because
          # `DEFAULTS` itself carries an `"effects" => {}` entry: once merged, "the file never wrote `effects:`"
          # and "the file wrote `effects: {}`" collapse to the same value and become indistinguishable to
          # {Configuration#initialize} ({Configuration#effects_written?} needs the difference). This is the only
          # place that distinction still exists.
          raw = load_with_includes(loaded)
          effects_key_present = raw.key?("effects")
          target_ruby_key_present = raw.key?("target_ruby")
          data = Defaults::DEFAULTS.merge(raw)
        end
        Configuration.new(autowire_default_plugins(data), effects_key_present, target_ruby_key_present || false)
                     .with_exclude_base(loaded && File.dirname(loaded))
                     .with_config_path(loaded)
      end

      # ADR-93 WD2 — default-wire the bundled `rigor-rbs-inline` plugin, in WD1's annotation-gated,
      # magic-comment-free mode, when an inline-RBS reader is available (ADR-141 WD5: the built-in parser of
      # `rbs` 4.1.0 or newer, or the upstream `rbs-inline` gem) and the user has not already listed the plugin.
      # Runs from {load} only — the real-project route — never from a bare {Configuration.new}, so the suite's
      # unit constructions do not auto-wire. The gate is presence-based (ADR-72's shape): an annotation-free
      # project pays only a comment scan and contributes nothing, so wiring it on cannot regress the run.
      # This partially reverses the ADR-27/ADR-31 auto-load deferral for this one bundled plugin (the executed
      # code is already vendored, not arbitrary third-party plugin code).
      # Opt out with a `plugins:` entry disabling it (`enabled: false`), or per-file `# rbs_inline: disabled`.
      def self.autowire_default_plugins(data)
        entries = Array(data["plugins"])
        return data if entries.any? { |entry| rbs_inline_plugin_entry?(entry) }
        return data unless Configuration.rbs_inline_library_resolvable?

        merged = data.dup
        merged["plugins"] = entries + [{
          "gem" => AUTOWIRED_RBS_INLINE_GEM,
          "id" => AUTOWIRED_RBS_INLINE_ID,
          "config" => { "require_magic_comment" => false }
        }]
        merged
      end

      # True when a `plugins:` entry (String or Hash, string- or symbol-keyed) already references the
      # `rigor-rbs-inline` plugin by gem name or by manifest id. Single-homed here so the CLI's
      # `--treat-all-as-inline-rbs` injection and the WD2 auto-wire gate agree on what "already listed" means.
      def self.rbs_inline_plugin_entry?(entry)
        case entry
        when String
          entry == AUTOWIRED_RBS_INLINE_GEM
        when Hash
          string_keyed = entry.to_h { |k, v| [k.to_s, v] }
          string_keyed["gem"] == AUTOWIRED_RBS_INLINE_GEM || string_keyed["id"] == AUTOWIRED_RBS_INLINE_ID
        else
          false
        end
      end

      # ADR-141 WD5 — true when an inline-RBS reader is available: the built-in parser or the `rbs-inline` gem,
      # as {Rigor::InlineRbsReader} resolves them. The method keeps its old name because specs stub it through
      # `Configuration`. With the built-in reader the default it is true on every `rbs` 4.1.0 or newer, gem or
      # not; on an older `rbs` it answers "the gem resolves", the question ADR-93 WD2 asked.
      def self.rbs_inline_library_resolvable?
        InlineRbsReader.reader_available?
      end

      # Returns the path to the config file Rigor would load under auto-discovery, or `nil` when neither
      # candidate exists. Public so the CLI / spec drift checks can introspect the resolved file.
      #
      # A candidate that is a directory is the same usage error an explicit `--config=<dir>` is (#3432), not a
      # silent skip to the next candidate: the user named that file by creating it, and a skip would analyse under
      # a configuration they did not write.
      def self.discover
        found = Defaults::DISCOVERY_ORDER.find { |candidate| File.exist?(candidate) }
        raise ConfigurationError, "config path is a directory: #{found}" if found && File.directory?(found)

        found
      end

      # #3432 — under `rigor mcp` the process's stdin is the JSON-RPC channel, so a configuration file that is not a
      # regular file (a FIFO, a device, `/dev/stdin`) would read the protocol stream or block the server. Inside this
      # block every file {read_yaml} reads — the `config` argument, the session default, an auto-discovered file and
      # every include — MUST be a regular file. The CLI runs outside it and keeps reading pipes and devices
      # (`--config=<(generate)`, `--config=/dev/null`), which its user asked for.
      #
      # The restriction is process-wide, not thread-local, so a command that loads its configuration on another
      # thread is still covered. It is a depth count rather than a saved-and-restored flag, so two blocks that overlap
      # and end out of order leave it off once both have ended.
      @regular_files_only_lock = Mutex.new
      @regular_files_only_depth = 0

      def self.regular_files_only
        @regular_files_only_lock.synchronize { @regular_files_only_depth += 1 }
        begin
          yield
        ensure
          @regular_files_only_lock.synchronize { @regular_files_only_depth -= 1 }
        end
      end

      def self.regular_files_only?
        @regular_files_only_lock.synchronize { @regular_files_only_depth.positive? }
      rescue Ractor::IsolationError
        # Inside a Ractor pool worker the lock is unshareable and unreadable. The restriction is entered
        # on the main process, whose expansion already filtered the files workers receive (#3472), so a
        # worker reads it as off instead of tripping on the lock.
        false
      end

      # Reads `path` (which MUST exist) plus every file listed in its `includes:` chain, merging them under the
      # order: included files first (in declaration order), then the current file's own keys override.
      # Relative paths inside each file are resolved against that file's directory. Public so the CLI can run
      # the include-aware load before applying `--treat-all-as-inline-rbs`'s plugin injection (see
      # {CLI::CheckCommand#load_check_configuration}).
      def self.load_with_includes(path, visited: Set.new)
        absolute = File.absolute_path(path)
        raise ConfigurationError, "circular include: #{absolute}" if visited.include?(absolute)

        raw = read_yaml(absolute)
        raise ConfigurationError, "config file must be a YAML mapping: #{absolute}" unless raw.is_a?(Hash)

        base_dir = File.dirname(absolute)
        includes = Array(raw.delete("includes") || [])
        reject_nul!(raw, absolute)
        data = resolve_paths_in(raw, base_dir)
        next_visited = visited + [absolute]
        merge_includes(data, includes, base_dir, next_visited)
      end

      # #433's sibling: a typo in the file the user is about to be told to fix is a configuration mistake
      # like any other, and escaped as a `Psych::SyntaxError` backtrace naming a file inside Ruby's stdlib.
      # Psych's own `#message` embeds the path in a parenthesised prefix that reads badly after `rigor: `,
      # so the position is re-rendered in the `path:line:column` form the rest of Rigor's output uses.
      #
      # #3432 — an alias (`*x`) or a tag/type `safe_load` refuses (`!ruby/object:…`, a `:symbol`) is the same kind of
      # mistake. Psych raises those without a position, so they name the file only. A directory or an unreadable
      # file reaching the read (an include, or a file whose mode changed after the CLI's check) is reported in the
      # words `--config` uses for it.
      def self.read_yaml(absolute)
        read_config_yaml(absolute, restricted: regular_files_only?) || {}
      rescue Psych::SyntaxError => e
        detail = [e.problem, e.context].compact.join(" ")
        raise ConfigurationError, "#{absolute}:#{e.line}:#{e.column}: not valid YAML: #{detail}"
      rescue Psych::BadAlias
        raise ConfigurationError, "#{absolute}: YAML aliases are not allowed in a Rigor configuration"
      rescue Psych::DisallowedClass => e
        raise ConfigurationError, "#{absolute}: YAML value not allowed in a Rigor configuration: #{e.message}"
      rescue Errno::EISDIR
        raise ConfigurationError, "config path is a directory: #{absolute}"
      rescue Errno::EACCES
        raise ConfigurationError, "config file not readable: #{absolute}"
      end

      # The one YAML read both routes share: the CLI's `--config` and auto-discovered files, and `rigor mcp`. The open
      # is binary and reads nothing: a `bom|utf-8` open sniffs the BOM at open time, which fails on a UTF-16 file (the
      # CLI's `safe_load_file` did, #3473) and blocks on a pipe a writer holds (`/dev/stdin` under `rigor mcp`) while
      # consuming its bytes. libyaml detects the encoding and skips a BOM itself. The YAML options are
      # `safe_load_file`'s.
      #
      # When `restricted`, the file type is checked on the open descriptor, not on the path beforehand, so a file
      # swapped for a FIFO between a check and the read is still refused; `O_NONBLOCK` keeps the open of a FIFO with
      # no writer from blocking. The CLI passes `restricted: false`, keeps reading pipes and devices, and opens them
      # blocking: a named FIFO whose writer has not opened yet must wait for it, not read as an empty file (#3484).
      def self.read_config_yaml(absolute, restricted:)
        flags = restricted ? File::RDONLY | File::NONBLOCK : File::RDONLY
        File.open(absolute, flags, binmode: true) do |io|
          if restricted
            stat = io.stat
            raise ConfigurationError, "config path is a directory: #{absolute}" if stat.directory?
            unless stat.file?
              raise ConfigurationError,
                    "config path is not a regular file: #{absolute} (rigor mcp reads only regular files)"
            end
          end

          YAML.safe_load(io, filename: absolute, aliases: false)
        end
      end

      def self.merge_includes(data, includes, base_dir, visited)
        return data if includes.empty?

        accumulated = {}
        includes.each do |inc|
          inc_path = check_include(inc, base_dir)

          accumulated = deep_merge(accumulated, load_with_includes(inc_path, visited: visited))
        end
        deep_merge(accumulated, data)
      end

      # The checks `CLI::Options.config_path` makes for `--config`, made for an include and naming the file that
      # references it (#3432). The NUL check comes before the path is made absolute, which raises on one. Answers the
      # include's absolute path.
      def self.check_include(inc, base_dir)
        where = "#{inc.inspect} (referenced from #{base_dir})"
        raise ConfigurationError, "include not found: #{where}" if inc.to_s.include?("\0")

        inc_path = ConfigPath.absolute(inc.to_s, base_dir)
        raise ConfigurationError, "include not found: #{where}" unless File.exist?(inc_path)
        raise ConfigurationError, "include is a directory: #{where}" if File.directory?(inc_path)
        raise ConfigurationError, "include not readable: #{where}" unless File.readable?(inc_path)

        inc_path
      end

      # #3471 — a NUL byte is never a legitimate part of a Rigor configuration, and a key that is read later as a path
      # or a name reaches a file-system or gem-name call that raises on it (`File.absolute_path`, `File.fnmatch?`,
      # `File.join`, `File.exist?`). So every string in the file's mapping, a key or a value at any depth, is checked
      # here, once per file read, before anything is resolved. The error names the dotted key path (`plugins[0]`,
      # `effects.snapshot.path`) and the file. `includes:` is removed from the mapping before this runs and is checked
      # by {check_include}, which names the file that references it.
      def self.reject_nul!(node, absolute, path = nil)
        case node
        when Hash
          node.each do |key, value|
            key_path = path ? "#{path}.#{key}" : key.to_s
            reject_nul_string!(key.to_s, key_path, absolute)
            reject_nul!(value, absolute, key_path)
          end
        when Array
          node.each_with_index { |item, index| reject_nul!(item, absolute, "#{path}[#{index}]") }
        when String
          reject_nul_string!(node, path, absolute)
        end
      end

      def self.reject_nul_string!(text, key_path, absolute)
        return unless text.include?("\0")

        raise ConfigurationError,
              "config key `#{key_path.gsub("\0") { '\0' }}` contains a NUL byte: #{absolute}"
      end

      # Per-file path resolution. Each path-bearing key listed in {PATH_KEYS} plus the nested
      # `plugins_io.allowed_paths:` entries get their relative paths expanded against the config file's
      # directory. `cache.path:` is intentionally left as-is so end-user messages (e.g. `--cache-stats` output)
      # keep the project-relative form the user wrote.
      def self.resolve_paths_in(data, base_dir)
        return data unless data.is_a?(Hash)

        out = data.dup
        PATH_KEYS.each { |key| resolve_path_key!(out, key, base_dir) }
        SCALAR_PATH_KEYS.each { |key| resolve_scalar_path_key!(out, key, base_dir) }
        resolve_plugins_io_paths!(out, base_dir)
        out
      end

      def self.resolve_path_key!(out, key, base_dir)
        return unless out.key?(key) && !out[key].nil?

        out[key] = Array(out[key]).map { |p| ConfigPath.absolute(p.to_s, base_dir) }
      end

      def self.resolve_scalar_path_key!(out, key, base_dir)
        return unless out.key?(key) && out[key].is_a?(String)

        out[key] = ConfigPath.absolute(out[key], base_dir)
      end

      def self.resolve_plugins_io_paths!(out, base_dir)
        plugins_io = out["plugins_io"]
        return unless plugins_io.is_a?(Hash) && plugins_io["allowed_paths"]

        duped = plugins_io.dup
        duped["allowed_paths"] = Array(plugins_io["allowed_paths"]).map { |p| ConfigPath.absolute(p.to_s, base_dir) }
        out["plugins_io"] = duped
      end

      def self.deep_merge(left, right)
        return right unless left.is_a?(Hash) && right.is_a?(Hash)

        merged = left.dup
        right.each do |key, value|
          merged[key] = merge_value(key, merged, value)
        end
        merged
      end

      # Most keys are right-wins (override) or recursively merged hashes. ADR-10 § "config-conflict
      # diagnostic" carves out `dependencies.source_inference[]`: the per-gem merge across `includes:` chains
      # needs union behaviour with mode-conflict detection. The Hash itself still merges deeply; only the
      # inner array gets concatenated so {Dependencies.from_h} sees every contributor's entries and can dedupe
      # them.
      def self.merge_value(key, merged, value)
        if key == "dependencies" && merged[key].is_a?(Hash) && value.is_a?(Hash)
          merge_dependencies_hash(merged[key], value)
        elsif merged.key?(key) && merged[key].is_a?(Hash) && value.is_a?(Hash)
          deep_merge(merged[key], value)
        else
          value
        end
      end

      def self.merge_dependencies_hash(left, right)
        out = deep_merge(left, right)
        left_si = Array(left["source_inference"])
        right_si = Array(right["source_inference"])
        both_empty = left_si.empty? && right_si.empty?
        out["source_inference"] = left_si + right_si unless both_empty
        out
      end

      private_class_method :merge_includes, :check_include, :read_config_yaml, :reject_nul!, :reject_nul_string!,
                           :resolve_paths_in, :deep_merge, :merge_value, :merge_dependencies_hash
    end
  end
end
