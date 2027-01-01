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
        "socket_gethostby.rbs" => "resolv",
        "delegator.rbs" => "delegate",
        "openssl_socket_timeout.rbs" => "openssl",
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
        "json_fragment.rbs" => ">= 4.3",
        # Issue #4509 — below 4.3 rbs declares the parameter and the return `untyped`, which reports nothing.
        "thread_handle_interrupt.rbs" => ">= 4.3",
        # rbs 4.4.0 follows Ruby 4.1 and no longer declares these methods, or declares them on a class Ruby 4.0
        # does not have. Ruby 4.0 still answers every one.
        "delegator.rbs" => ">= 4.4",
        "object_space_id2ref.rbs" => ">= 4.4",
        "openssl_socket_timeout.rbs" => ">= 4.4",
        "socket_gethostby.rbs" => ">= 4.4"
      }.freeze
      private_constant :RBS_LINE_CORE_OVERLAYS

      # Overlay modules whose methods every owner question answers as the class's: the overlay corrects only the
      # method's signature, and Ruby has no such module. {GuardedDefinitionBuilder} rewrites the owner as it builds a
      # definition. A further row needs proof that the module's method runs no project code, however it is called:
      # an owner read as core keeps a guard's narrowing across the call.
      OWNER_STAND_INS = {
        "::RigorCoreOverlay::ErrnoInitialize" => "::SystemCallError"
      }.freeze

      module_function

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
