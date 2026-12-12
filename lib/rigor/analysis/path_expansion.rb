# frozen_string_literal: true

require_relative "../rooted_glob"
require_relative "diagnostic"

module Rigor
  module Analysis
    # ADR-87 WD4 — project file-set expansion shared by the {Analysis::Runner} (miss path) and the
    # boot-slimming {RunCacheProbe}, so both resolve the IDENTICAL analyzed-path SET that feeds the run cache
    # key's `paths` slot. A directory argument globs `**/*.rb` and drops excluded paths; a `.rb` file argument
    # is taken verbatim; anything else contributes no files here (the Runner layers its own path-error
    # diagnostics and buffer / in-memory handling on top — none of which add or remove files for an ordinary
    # on-disk check, so the two file sets agree).
    #
    # #1991 — also the one place a path that names neither a directory nor a `.rb` file is worded and
    # severity-graded, so `rigor check` and `rigor sig-gen` report the same path error the same way.
    module PathExpansion
      RUBY_GLOB = "**/*.rb"
      NO_SUCH_PATH = "no such file or directory"
      NOT_A_RUBY_FILE = "not a Ruby file (expected `.rb` or a directory)"

      module_function

      # The `.rb` files an ordinary (non-buffer) check over `paths` would analyze.
      def ruby_files(paths, exclude_patterns, base: Dir.pwd)
        Array(paths).flat_map do |path|
          path = normalize_path_encoding(path)
          if File.directory?(path)
            directory_files(path, exclude_patterns, base: base)
          elsif File.file?(path) && path.end_with?(".rb")
            [path]
          else
            []
          end
        end
      end

      # The `[path, message]` pairs for each of `paths` that names neither a directory nor a `.rb` file,
      # worded as `rigor check` words them.
      def unusable(paths)
        Array(paths).each_with_object([]) do |path, bad|
          path = normalize_path_encoding(path)
          next if File.directory?(path) || (File.file?(path) && path.end_with?(".rb"))

          bad << [path, unusable_message(path)]
        end
      end

      def unusable_message(path)
        File.exist?(path) ? NOT_A_RUBY_FILE : NO_SUCH_PATH
      end

      # The diagnostics for `bad` (from {unusable}). A bad path among valid ones is a warning that it was
      # skipped; a bad path that leaves nothing to analyse is an error, so a lone typo is not masked.
      def diagnostics(bad, any_files:)
        severity = any_files ? :warning : :error
        suffix = any_files ? " (skipped)" : ""
        bad.map do |path, message|
          Diagnostic.new(path: path, line: 1, column: 1, message: "#{message}#{suffix}", severity: severity)
        end
      end

      def directory_files(dir, exclude_patterns, base: Dir.pwd)
        dir = normalize_path_encoding(dir)
        files = reject_excluded(RootedGlob.glob(dir, RUBY_GLOB), exclude_patterns, base: base)
        # Issue #3472 — under `rigor mcp` a FIFO named `*.rb` inside a source directory would block
        # whichever reader reaches it first (the discovery index, the parser, the cache digest), so
        # discovery drops non-regular files there. Explicit file arguments need no such drop: they are
        # already gated by `File.file?` in {.ruby_files} and {.unusable}.
        return files unless defined?(::Rigor::Configuration::Loader) &&
                            ::Rigor::Configuration::Loader.regular_files_only?

        files.select { |path| File.file?(path) }
      end

      # The configured project files, expanded as `rigor check` expands its configured paths: a directory globs,
      # any other entry (a file, or a path that does not exist) is kept verbatim and left to the reader to skip.
      # The file list a cross-file discovery seed is folded over ({Protection::DiscoverySeed}).
      def configured_files(configuration)
        Array(configuration.paths).flat_map do |path|
          path = normalize_path_encoding(path)
          # Issue #3472 — under `rigor mcp` an existing non-regular entry kept verbatim here would be
          # read by the discovery seed and block; a missing path stays verbatim (its reader skips it).
          if defined?(::Rigor::Configuration::Loader) && ::Rigor::Configuration::Loader.regular_files_only? &&
             File.exist?(path) && !File.file?(path) && !File.directory?(path)
            next []
          end

          next [path] unless File.directory?(path)

          directory_files(path, configuration.exclude_patterns, base: configuration.exclude_base)
        end
      end

      # `exclude_patterns` are matched with `File.fnmatch?` WITHOUT `FNM_PATHNAME`, so `**`/`*` span separators
      # (the patterns behave like substring globs) — the exact semantics the Runner's directory glob applies.
      #
      # #1576 — a RELATIVE pattern (a leading `./` is ignored) is matched against the file's path relative to
      # `base` (the config file's directory, or the working directory with no config), so the same file is
      # excluded whether `paths:` (absolute) or an argument (relative) named it.
      #
      # Two spellings are tried. The LOGICAL one (the path as given, against the logical base) counts only when
      # the file lies inside the base; it is what lets a symlinked `lib` match `lib/gen/**`. The REALPATH one
      # (realpath of the file against realpath of the base) is the only one used for a file outside the base, and
      # it also catches a base or file spelled through a different symlink root (macOS `/tmp` vs `/private/tmp`).
      # Neither shows a directory name above the base: a file outside it comes out as `../…`, so `**/tmp/**`
      # cannot exclude a project merely located under a `tmp/`, while `**/vendor/bundle/**` still reaches
      # `../other/vendor/bundle/x.rb`. The pattern is also tried against `/<relative>`, because without
      # `FNM_PATHNAME` the unanchored `**/tmp/**` needs a leading `/` to match a top-level `tmp/x.rb` (and `*`
      # never matches a leading `.`, as in `../other`). A pattern starting with `.` therefore also matches files
      # outside the base. An ABSOLUTE pattern is matched only against the absolute path (logical, then real).
      def reject_excluded(file_list, exclude_patterns, base: Dir.pwd)
        return file_list if exclude_patterns.empty?

        absolute_patterns, relative_patterns = exclude_patterns.partition { |pattern| pattern.start_with?("/") }
        relative_patterns = relative_patterns.map { |pattern| pattern.sub(%r{\A(?:\./+)+}, "") }
        # Issue #3486 (review) — the base and cwd arrive locale-tagged under a non-UTF-8 locale
        # while the glob results are UTF-8; comparing them raised Encoding::CompatibilityError.
        # Normalizing every side to UTF-8 (bytes unchanged) keeps the comparison tag-only.
        logical_base = File.absolute_path(normalize_path_encoding(base))
        context = { cwd: normalize_path_encoding(Dir.pwd), base: logical_base,
                    real_base: real_directory(logical_base), real_dirs: {} }
        file_list.map { |path| normalize_path_encoding(path) }
                 .reject { |path| excluded?(path, absolute_patterns, relative_patterns, context) }
      end

      def excluded?(path, absolute_patterns, relative_patterns, context)
        logical = File.absolute_path(path, context.fetch(:cwd))
        base = context.fetch(:base)
        inside = logical.start_with?("#{base}/")
        return true if inside && matches_relative?(relative_patterns, logical.byteslice((base.bytesize + 1)..))
        return true if absolute_patterns.any? { |pattern| File.fnmatch?(pattern, logical) }

        real = real_file(logical, context.fetch(:real_dirs))
        return false if real == logical && inside && context.fetch(:real_base) == base

        matches_relative?(relative_patterns, relative_path(real, context.fetch(:real_base))) ||
          (real != logical && absolute_patterns.any? { |pattern| File.fnmatch?(pattern, real) })
      end

      def relative_path(absolute, base)
        return absolute.byteslice((base.bytesize + 1)..) if absolute.start_with?("#{base}/")

        Pathname.new(absolute).relative_path_from(Pathname.new(base)).to_s
      end

      def matches_relative?(patterns, relative)
        candidates = [relative, "/#{relative}"]
        patterns.any? { |pattern| candidates.any? { |candidate| File.fnmatch?(pattern, candidate) } }
      end

      def real_directory(dir)
        File.realpath(dir)
      rescue SystemCallError
        File.absolute_path(dir)
      end

      # Issue #3486 — argv arrives tagged with the locale encoding
      # (`Encoding.default_external` under `LC_ALL=ja_JP.SJIS` is Windows-31J) while the names on disk
      # are UTF-8 bytes, so file checks transcode the tagged bytes and never find the file. Rigor's
      # path space is UTF-8: a path whose bytes are valid UTF-8 is re-tagged UTF-8 (bytes unchanged,
      # so non-UTF-8 locales find the same names they spell); a path whose bytes are not valid UTF-8
      # keeps its tag and today's behaviour. Glob results already arrive UTF-8-tagged.
      def normalize_path_encoding(path)
        string = path.to_s
        return string if string.encoding == Encoding::UTF_8

        utf8 = string.dup.force_encoding(Encoding::UTF_8)
        utf8.valid_encoding? ? utf8 : string
      end

      def real_file(absolute, real_dirs)
        dir = File.dirname(absolute)
        real_dir = real_dirs[dir] ||= real_directory(dir)
        File.join(real_dir, File.basename(absolute))
      end
    end
  end
end
