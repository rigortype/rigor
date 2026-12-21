# frozen_string_literal: true

require "digest"

require_relative "descriptor"
require_relative "engine_source"
require_relative "file_digest"
require_relative "../rooted_glob"
require_relative "../environment/unreadable_signature"

module Rigor
  module Cache
    # Shared descriptor builder for cache producers that depend on the RBS environment (constant table,
    # known-class set, future Marshal-clean reflection artefacts). Every consumer attaches the same slots —
    # the `rbs` gem row, a digest row per signature file, and the `rbs.libraries` / `rbs.virtual_rbs` /
    # `rbs.deferred_signature_paths` / `engine-source` config rows — so factoring the construction here keeps
    # the producers small and ensures invalidation behaves identically across them.
    module RbsDescriptor
      # The key every `rbs.*` producer shares ({RbsCacheProducer#fetch}): `rbs.environment`,
      # `rbs.constant_type_table`, `rbs.class_ancestor_table`, `rbs.known_class_names`,
      # `rbs.class_type_param_names`.
      #
      # Issue #1014 — the engine-source row is here, not in {.config_entries}, because these are
      # computed-value slots: what they hold is not the RBS the descriptor digests but what Rigor's own code
      # made of it. `rbs.constant_type_table` stores `Inference::RbsTypeTranslator.translate` output and
      # `rbs.class_ancestor_table` the chains `RbsClassAncestorTable.compute` walks out of
      # `instance_definition`, so an engine edit to either moved the value while the key stood still: the
      # run-result key moved (#285) and the run re-analysed, then read the previous build's table. Both were
      # reproduced cross-build on a fixture — a true positive dropped, and a `flow.unreachable-clause` false
      # positive served — before this row was added.
      #
      # {.config_entries} deliberately does NOT get it: that half is what the ADR-45 run cache key reads
      # ({.build_run}), and `RunCacheKey` already contributes the identical row from
      # `EngineSource.key_config_entries` itself. Adding it there would duplicate the row in the run key and
      # would have to be reconstructible by the boot-slimming probe, which builds `config_entries` without a
      # loader.
      #
      # @raise EngineSource::Unavailable — an engine that cannot be identified must not be keyed by its
      #   inputs alone; {RbsCacheProducer.fetch} turns this into an uncached compute.
      def self.build(loader)
        # FIRST, before {.file_entries} digests the whole signature tree: the {EngineSource::Unavailable}
        # path discards this descriptor entirely, and a SHA-256 of every `.rbs` under every signature root is
        # the expensive way to reach that conclusion.
        engine = EngineSource.key_config_entries
        Descriptor.new(
          gems: engine_gem_entries,
          files: file_entries(loader),
          configs: config_entries(loader) + env_only_config_entries(loader) + engine
        )
      end

      # Lazy-files variant for the ADR-45 run-diagnostics record-and-validate cache. The cache KEY reads only
      # `gems` + `configs` ({Runner#run_key_descriptor}); the RBS signature-tree `files` are read solely on a
      # MISS, by the dependency descriptor ({Runner#run_dependency_descriptor}). So a warm HIT never digests
      # the (large, vendored) RBS tree. {RunDescriptor} is NOT a {Descriptor} — it is never composed, hashed,
      # or `==`'d, only its four readers are consulted — so deferring `files` costs no soundness, and `gems`
      # / `configs` match {.build}'s shared slots (the key is unchanged; the slots the env key adds on top,
      # {.env_only_config_entries} and the #1014 `engine-source` row, are never read here — `RunCacheKey`
      # contributes the identical engine-source row itself, from the same
      # `EngineSource.key_config_entries`).
      def self.build_run(loader)
        RunDescriptor.new(loader: loader, gems: engine_gem_entries, configs: config_entries(loader))
      end

      # The `gems` + `configs` slots the run cache key reads. Cheap — no RBS env load, no file digesting
      # (only the configured library names + any plugin-synthesised virtual RBS are hashed).
      def self.config_entries(loader)
        [libraries_entry(loader.libraries), virtual_rbs_entry(loader)].compact
      end

      # Issue #610 — the slots only the env-cache KEY reads, on top of {.config_entries}. Which of the
      # loader's `signature_paths:` are DEFERRED (a bundled plugin's `sig/`, loaded last and allowed to
      # stand down against a colliding generic arity) changes the env built from byte-identical files, so
      # the partition belongs in the key: moving a plugin's `sig/` between `plugins:` and an explicit
      # `signature_paths:` entry changes no file, and an env cached before the producer honoured the
      # partition must read as a miss once. Kept OUT of {.config_entries} deliberately — the run-result
      # key already digests the whole resolved configuration (`RunCacheKey`), and its boot-slimming probe
      # reconstructs {.config_entries} without loading a plugin, so an entry there that it cannot rebuild
      # would turn the warm fast lane into a permanent miss on every project that enables a bundled plugin.
      def self.env_only_config_entries(loader)
        [deferred_signature_paths_entry(loader), project_signature_paths_entry(loader), core_root_entry(loader),
         subordinate_signature_paths_entry(loader), library_signature_paths_entry(loader)].compact
      end

      # Issue #2517 — which directory the env loaded core from. The selected core's files are digested by
      # {.file_entries} too, so this row is the identity of the choice and those rows its contents: switching
      # between two roots with byte-identical files still re-keys. Absent for the default core, whose identity
      # is the `rbs` gem row, so every project without the setting keeps its key.
      def self.core_root_entry(loader)
        core_root = selected_core_root(loader)
        return nil if core_root.nil?

        Descriptor::ConfigEntry.new(key: "rbs.core_root", value_hash: Digest::SHA256.hexdigest(core_root.to_s))
      end

      private_class_method :core_root_entry

      # The loader's issue #2517 core root as a Pathname, or nil for the default core.
      def self.selected_core_root(loader)
        core_root = loader.respond_to?(:core_root) ? loader.core_root : nil
        core_root.nil? ? nil : Pathname(core_root)
      end

      private_class_method :selected_core_root

      # {.selected_core_root} as the signature roots it adds: none for the default core.
      def self.core_root_dirs(loader)
        core_root = selected_core_root(loader)
        core_root.nil? ? [] : [core_root]
      end

      private_class_method :core_root_dirs

      # Issue #2422 — which of the loader's `signature_paths:` are the project's own changes the env built from
      # byte-identical files: a bundled plugin's method composes with another source's as an overload, but stands
      # down to the project's own. Only read when a plugin defers signatures, so a project without one keeps its
      # key.
      def self.project_signature_paths_entry(loader)
        return nil unless loader.respond_to?(:project_signature_paths) && loader.respond_to?(:deferred_signature_paths)
        return nil if Array(loader.deferred_signature_paths).empty?

        own = Array(loader.project_signature_paths).map(&:to_s).sort
        return nil if own.empty?

        Descriptor::ConfigEntry.new(
          key: "rbs.project_signature_paths",
          value_hash: Digest::SHA256.hexdigest(own.join("\n"))
        )
      end

      private_class_method :project_signature_paths_entry

      def self.deferred_signature_paths_entry(loader)
        return nil unless loader.respond_to?(:deferred_signature_paths)

        deferred = Array(loader.deferred_signature_paths).map(&:to_s).sort
        return nil if deferred.empty?

        Descriptor::ConfigEntry.new(
          key: "rbs.deferred_signature_paths",
          value_hash: Digest::SHA256.hexdigest(deferred.join("\n"))
        )
      end

      private_class_method :deferred_signature_paths_entry

      # Issue #2978 — which of the loader's `signature_paths:` stand down member by member to the rest (a bundle gem's
      # collection copy behind its own `sig/`) changes the env built from byte-identical files, as the deferred
      # partition does. Absent when there is none, so every other project keeps its key.
      def self.subordinate_signature_paths_entry(loader)
        return nil unless loader.respond_to?(:subordinate_signature_paths)

        subordinate = Array(loader.subordinate_signature_paths).map(&:to_s).sort
        return nil if subordinate.empty?

        Descriptor::ConfigEntry.new(
          key: "rbs.subordinate_signature_paths",
          value_hash: Digest::SHA256.hexdigest(subordinate.join("\n"))
        )
      end

      private_class_method :subordinate_signature_paths_entry

      # Issues #3030 / #3044 — which of the loader's `signature_paths:` are a library's (an `rbs collection` gem
      # directory, a bundled gem's `sig/`) decides whether their `_`-prefixed directories load, so it changes the env
      # built from byte-identical files. Absent when there is none, so a project with neither keeps its key.
      def self.library_signature_paths_entry(loader)
        return nil unless loader.respond_to?(:library_signature_paths)

        library = Array(loader.library_signature_paths).map(&:to_s).sort
        return nil if library.empty?

        Descriptor::ConfigEntry.new(
          key: "rbs.library_signature_paths",
          value_hash: Digest::SHA256.hexdigest(library.join("\n"))
        )
      end

      private_class_method :library_signature_paths_entry

      # Public (ADR-87 WD4) so the boot-slimming run-cache probe reconstructs the identical `gems` +
      # `rbs.libraries` key slots the runner writes, from the config-derived library list, without a loader.
      def self.rbs_gem_entry
        Descriptor::GemEntry.new(name: "rbs", requirement: ">= 0", locked: ::RBS::VERSION.to_s)
      end

      # The `prism` gem the analyzer runs on: it parses every file, ships the `prism` library's RBS, and decides
      # which `data/vendored_gem_sigs/` supplements load (`RbsLoader::PRISM_LINE_VENDORED_DIRS`), so a switch
      # between its release lines must re-key the env and run caches as an `rbs` switch does. Read from the
      # activated gem spec, so the ADR-87 WD4 boot-slimming probe builds it without loading the parser; the spec is
      # the gem `require "prism"` loads, so it names the `Prism::VERSION` the loader gates on.
      def self.prism_gem_entry
        Descriptor::GemEntry.new(name: "prism", requirement: ">= 0", locked: prism_version)
      end

      def self.prism_version
        spec = Gem.loaded_specs["prism"]
        return spec.version.to_s if spec

        require "prism"
        ::Prism::VERSION.to_s
      end

      # The `gems` slot the env, run and boot-probe keys share.
      def self.engine_gem_entries = [rbs_gem_entry, prism_gem_entry]

      # @param comparator — `:digest` (default) for the env-cache KEY descriptor ({.build}), where the
      #   value must be deterministic; `:stat` (ADR-87 WD1) for the validation-only run-dependency descriptor
      #   ({RunDescriptor#files}), where the stat tier short-circuits the SHA-256 on an unmoved file.
      def self.file_entries(loader, comparator: :digest)
        # Issue #2517 — a selected core is project input like `signature_paths:`, not the engine-versioned `rbs`
        # gem tree, so an edit in place must move the key.
        roots = core_root_dirs(loader) + loader.signature_paths +
                Rigor::Environment::RbsLoader.vendored_gem_sig_paths +
                Rigor::Environment::RbsLoader.core_overlay_sig_paths +
                Rigor::Environment::RbsLoader.capability_role_sig_paths
        roots.flat_map do |root|
          next [] unless root.directory?

          RootedGlob.glob(root, "**/*.rbs").map do |path|
            digest = signature_file_digest(path)
            if comparator == :stat
              Descriptor::FileEntry.stat(path: path, digest: digest)
            else
              Descriptor::FileEntry.new(path: path, comparator: :digest, value: digest)
            end
          end
        end
      end

      # Issue #3002 — the value a signature file's row carries when the file cannot be read (`chmod 000`, a
      # directory named `*.rbs`, a file removed after the glob, a symlink loop — #3469). Not a hex digest, so it
      # never equals a readable file's; the row therefore moves the env key, and validates stale, once the file can
      # be read again.
      UNREADABLE_DIGEST = "unreadable"

      # A signature file's content digest, or {UNREADABLE_DIGEST} for a file the RBS loader skips as unreadable
      # (both rescue {Environment::UnreadableSignature::ERRORS}). The cached run then loads what a `--no-cache`
      # run loads instead of crashing on the digest. Also the per-file digest of
      # {IncrementalSnapshot.fingerprint}'s `sig:`, `core:` and `bundle-sig` parts.
      def self.signature_file_digest(path)
        # Issue #3472 — under `rigor mcp` a FIFO signature file would block the digest read; refuse it
        # in the configuration read's shape before hashing (a {ConfigurationError} is not one of the
        # unreadable errors below, so it propagates as the usage error it is).
        if defined?(::Rigor::Configuration) && ::Rigor::Configuration.respond_to?(:refuse_non_regular_file!)
          ::Rigor::Configuration.refuse_non_regular_file!(path, kind: "signature")
        end

        FileDigest.hexdigest(path)
      rescue *Environment::UnreadableSignature::ERRORS
        UNREADABLE_DIGEST
      end

      # Issue #979 — the directory-LISTING rows for the signature roots, one {Descriptor::GlobEntry} per
      # root over `**/*.rbs`. {.file_entries} answers "did any signature file I read change", which is a
      # question only about files that existed when the run recorded its dependencies; a `sig/roles.rbs`
      # written afterwards is in no row, so the ADR-45 run-result slot validated fresh and the warm run kept
      # serving diagnostics computed without it. A glob row is the same edge {Plugin::IoBoundary} records
      # for a listed directory (#954): re-globbing on the next run sees the appearance, and one row per root
      # (not per file) keeps the cost a single `Dir.glob`.
      #
      # The rows are `:names` mode, not the default `:stat`: the question they add is which signature files
      # EXIST, and every edit to one of them is already carried by that file's own ADR-87 WD1 `:stat` row —
      # which survives a moved stat tuple by falling back to its recorded content digest. A stat-mode glob
      # would not, so a `git checkout`, a `bundle install`, or a CI run with a restored cache over a fresh
      # checkout — none of which changes a byte of RBS — would turn every warm run into a full re-analysis.
      # Names mode also reads no stat, so it neither pays for nor perturbs the per-run validation-stat memo.
      #
      # Scoped to the loader's own roots — the project's `signature_paths:` (including the auto-detected
      # `sig/`), the bundled-plugin `sig/` trees (ADR-25), the bundle walk, `rbs collection`, the ADR-72
      # overlays. Rigor's own `data/` trees ({RbsLoader.vendored_gem_sig_paths}, `.core_overlay_sig_paths`,
      # `.capability_role_sig_paths`) are engine-owned: a file appears under one only when the engine tree is
      # edited, which normally arrives with the `lib/` change that reads it and so re-keys every
      # computed-value slot through {EngineSource} — including, since #1014, this descriptor itself, which
      # until then carried no such row. They get file rows and no glob — a glob there would cost
      # every project a stat walk of the vendored gem-signature tree per warm run to catch an
      # engine-development edit.
      def self.glob_entries(loader)
        # Deduplicated by path: a root reachable twice (an explicit `signature_paths:` entry that is also a
        # bundled plugin's `sig/`, #610) would otherwise contribute two rows whose stat signatures race.
        # Issue #2517 — and the selected core's root, where a file appearing is as much a new input.
        entries = (core_root_dirs(loader) + loader.signature_paths).uniq(&:to_s).filter_map do |root|
          next unless root.directory?

          Descriptor::GlobEntry.compute(root: root.to_s, pattern: File.join("**", "*.rbs"), mode: :names)
        end
        # Issue #3481 — one listing row for the collection install root itself: which gem directories
        # EXIST decides coverage (and with it the bundled overlays), so an empty `<gem>/<version>/`
        # directory appearing or disappearing must move the validation although no `.rbs` file set
        # changes. Recorded whether or not the root exists yet, for the reverse direction. `:kinds`,
        # not `:names` (review): a version directory replaced by a same-named file reads as missing
        # by discovery and must move the row too.
        if loader.respond_to?(:collection_root) && loader.collection_root
          entries << Descriptor::GlobEntry.compute(
            root: loader.collection_root.to_s, pattern: File.join("*", "*"), mode: :kinds
          )
        end
        entries
      end

      # @param library_names — the loader's merged library list (or, on the WD4 probe
      #   path, `Environment::BaseLibraries.resolve` reconstructed without a loader).
      def self.libraries_entry(library_names)
        sorted = library_names.map(&:to_s).sort
        Descriptor::ConfigEntry.new(
          key: "rbs.libraries",
          value_hash: Digest::SHA256.hexdigest(sorted.join("\n"))
        )
      end

      # ADR-32 WD5 — encode the loader's virtual_rbs set into a `ConfigEntry` so the env cache invalidates when
      # a plugin-contributed synthesised RBS string changes (or appears for the first time). Returns nil when
      # the loader has no virtual_rbs entries, so callers without any synthesizer-emitting plugin pay zero
      # descriptor cost.
      def self.virtual_rbs_entry(loader)
        return nil unless loader.respond_to?(:virtual_rbs)
        return nil if loader.virtual_rbs.nil? || loader.virtual_rbs.empty?

        sorted_pairs = loader.virtual_rbs.sort_by { |name, _content| name }
        joined = sorted_pairs.map { |name, content| "#{name}\0#{content}" }.join("\n\0\n")
        Descriptor::ConfigEntry.new(
          key: "rbs.virtual_rbs",
          value_hash: Digest::SHA256.hexdigest(joined)
        )
      end

      private_class_method :virtual_rbs_entry

      # The lazy-files run descriptor {RbsDescriptor.build_run} returns. Exposes the four readers the
      # run-diagnostics cache consults — `gems` + `configs` are supplied eagerly (they feed the cache KEY,
      # and are cheap); `files` (the RBS signature-tree digests) and `globs` (#979, the per-root listing
      # rows) are read only on a MISS, computed once on first access and memoised, so a warm HIT pays for
      # neither.
      class RunDescriptor
        attr_reader :gems, :configs

        def initialize(loader:, gems:, configs:)
          @loader = loader
          @gems = gems
          @configs = configs
        end

        # Issue #979 — one directory-listing row per signature root, so a `.rbs` file APPEARING under one
        # (or vanishing from it) invalidates the run-result slot. Memoised for the same reason `files` is:
        # a collecting run asks twice about the same post-run world.
        def globs
          @globs ||= RbsDescriptor.glob_entries(@loader)
        end

        def files
          # ADR-87 WD1 — this descriptor is validated (never a cache key), so the RBS signature tree rides the
          # stat-then-digest `:stat` tier: a warm run stat-checks the (large, vendored) tree instead of
          # re-hashing it.
          @files ||= RbsDescriptor.file_entries(@loader, comparator: :stat)
        end
      end
    end
  end
end
