# frozen_string_literal: true

module Rigor
  class Environment
    # Which `data/core_overlay/` files load only with a stdlib library or only on some `rbs` release lines. {RbsLoader}
    # asks {.loads?} for each file; its `LIBRARY_SUPPLEMENT_VENDORED_DIRS` comment says why a supplement needs its
    # library, and which re-openings are deliberately not listed here.
    module CoreOverlayTables
      # Keyed by `data/core_overlay/` file basename. Files not listed here re-open Ruby-core classes (or
      # add self-contained declarations) and stay unconditional.
      LIBRARY_SUPPLEMENT_CORE_OVERLAYS = {
        "resolv.rbs" => "resolv",
        "string_scanner.rbs" => "strscan",
        "bigdecimal.rbs" => "bigdecimal",
        "uri.rbs" => "uri",
        "json.rbs" => "json",
        "json_fragment.rbs" => "json",
        # Issue #4200.
        "open3.rbs" => "open3",
        # Issue #4400.
        "openssl.rbs" => "openssl",
        # `socket` is not requested by name: it comes in as `resolv`'s manifest dependency.
        "addrinfo.rbs" => "resolv",
        "csv_gaps.rbs" => "csv"
      }.freeze
      private_constant :LIBRARY_SUPPLEMENT_CORE_OVERLAYS

      # `data/core_overlay/` files that fill a hole only some `rbs` release lines have, keyed by file basename
      # to the `rbs` version requirement they load under: under `<`, each declares methods or overloads a later
      # line declares upstream. The env-cache key already carries `RBS::VERSION` ({Cache::RbsDescriptor.rbs_gem_entry}),
      # so switching lines re-keys.
      # The requirement is a String, not a `Gem::Requirement`, so the constant stays `Ractor.shareable?`.
      RBS_LINE_CORE_OVERLAYS = {
        "hash_rbs3.rbs" => "< 4.0",
        # Issue #3954 — rbs 4.3.0 core declares `Enumerator::Lazy`'s chaining methods (aliases
        # included) and stdlib `psych` declares `Psych.parse` / `parse_stream`; the full overlays
        # would duplicate them (`DuplicatedMethodDefinitionError` degrades the whole class).
        "enumerator.rbs" => "< 4.3",
        "psych.rbs" => "< 4.3",
        # Issue #3244 - upstream rbs declares the blockless `minmax_by` with the block-taking
        # answer (`() -> [ E?, E? ]`); 4.4.0.pre.1 answers an `Enumerator` (ruby/rbs#3360), so
        # the overlay's second copy must not load there.
        "enumerable_minmax_by.rbs" => "< 4.4",
        # Issue #4177 — rbs 4.4.0 core declares these Ruby 4.1 additions itself. A `RigorCoreOverlay`
        # module's method would only be overridden there, but an `| ...` continuation would repeat an overload.
        "array_index_offset.rbs" => "< 4.4",
        "dir.rbs" => "< 4.4",
        "enumerator_lazy_tap_each.rbs" => "< 4.4",
        "enumerator_lazy_tap_each_rbs35.rbs" => "< 4.4",
        "env.rbs" => "< 4.4",
        # Issue #4394 — rbs 4.4.0 core declares Ruby 4.1's `AbstractMethodError`; the overlay stands down
        # there the way the other 4.1 files do (#4177).
        "errors.rbs" => "< 4.4",
        "gc.rbs" => "< 4.4",
        "gc_profiler.rbs" => "< 4.4",
        "integer.rbs" => "< 4.4",
        "io_buffer.rbs" => "< 4.4",
        "kernel.rbs" => "< 4.4",
        "match_data.rbs" => "< 4.4",
        "module.rbs" => "< 4.4",
        # Issue #4396 — Ruby 4.1 promotes `Monitor` to core `Thread::Monitor`; rbs 4.4.0 declares it upstream.
        "monitor.rbs" => "< 4.4",
        # Issue #4400 — rbs 4.4.0 declares `OpenSSL::PKey::PKey#encapsulate`/`#decapsulate` and `OpenSSL::HPKE`
        # upstream in `stdlib/openssl/0/openssl.rbs`.
        "openssl.rbs" => "< 4.4",
        "proc.rbs" => "< 4.4",
        "ractor_port_timeout.rbs" => "< 4.4",
        "ractor_ruby41.rbs" => "< 4.4",
        "range_clamp.rbs" => "< 4.4",
        "ruby_vm_yjit.rbs" => "< 4.4",
        "source_range.rbs" => "< 4.4",
        "string.rbs" => "< 4.4",
        "json_fragment.rbs" => ">= 4.3"
      }.freeze
      private_constant :RBS_LINE_CORE_OVERLAYS

      # The namespace an overlay declares a method on when it adds one through `include` / `extend`, so that another
      # declaration of the same method overrides it instead of colliding (`data/core_overlay/process.rbs`).
      OVERLAY_MODULE_PREFIX = "RigorCoreOverlay::"
      private_constant :OVERLAY_MODULE_PREFIX

      module_function

      # @param name — an RBS class or module name, `::`-rooted or not.
      # @return true when `name` is one of those modules.
      def overlay_module?(name)
        name.to_s.delete_prefix("::").start_with?(OVERLAY_MODULE_PREFIX)
      end

      # @param path — a `data/core_overlay/` file.
      # @param loaded_library_names — libraries that actually resolved on this loader.
      # @return true when `path`'s library, if it has one, loaded, and the running `rbs` is on its line, if it has one.
      def loads?(path, loaded_library_names)
        library = LIBRARY_SUPPLEMENT_CORE_OVERLAYS[path.basename.to_s]
        (library.nil? || loaded_library_names.include?(library)) && rbs_line_matches?(path)
      end

      # @param path — a `data/core_overlay/` file.
      # @return true when `path` is not tied to an `rbs` release line, or the running `rbs` is on its line.
      def rbs_line_matches?(path)
        requirement = RBS_LINE_CORE_OVERLAYS[path.basename.to_s]
        requirement.nil? || Gem::Requirement.new(requirement).satisfied_by?(Gem::Version.new(::RBS::VERSION))
      end
      private_class_method :rbs_line_matches?
    end
  end
end
