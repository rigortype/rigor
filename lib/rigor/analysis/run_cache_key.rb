# frozen_string_literal: true

require "digest"
# ADR-87 WD4 — the `rbs` and `prism` gems' versions feed the cache key's `gems` slot
# (`RbsDescriptor.engine_gem_entries`). Load only rbs's version constant (not the full RBS parser / env), and read
# prism's from its activated gem spec, so the boot-slimming probe can build the key without paying for — or
# `$LOADED_FEATURES`-touching — the RBS machinery or the parser. Falls back to the full gem only if
# this build of `rbs` has no standalone version file.
begin
  require "rbs/version"
rescue LoadError
  require "rbs"
end

require_relative "path_expansion"
require_relative "../version"
require_relative "../cache/descriptor"
require_relative "../cache/engine_source"
require_relative "../cache/file_digest"
require_relative "../cache/rbs_descriptor"
require_relative "../environment/default_libraries"
# Both resolvers are leaf files (no requires beyond `yaml`), so the boot-slimming probe reaches the two
# lockfile paths without loading `rigor/environment` or the RBS machinery.
require_relative "../environment/lockfile_resolver"
require_relative "../environment/rbs_collection_discovery"
# A leaf file (it loads only the cache descriptor), unlike `dependency_source_inference`, whose walker loads the
# inference engine the boot-slimming probe exists to avoid.
require_relative "dependency_source_inference/gem_resolver"
require_relative "shadow_harness"

module Rigor
  module Analysis
    # ADR-45 / ADR-87 WD4 — the stable run-result cache KEY, built in ONE place so the miss path (the
    # {Analysis::Runner}) and the boot-slimming hit path (the {RunCacheProbe}) can never drift out of key
    # agreement. The key reads the stable inputs known before analysis: the `rbs` gem version, the resolved
    # RBS library list, a digest of the whole resolved configuration, the engine + schema + `--explain`
    # triple, the running Ruby, and the analyzed-path SET.
    #
    # The ONLY difference between the two callers is the `rbs_config_entries` slot: the Runner passes the
    # loader's `RbsDescriptor.config_entries` (which include a `rbs.virtual_rbs` entry when a plugin's
    # `source_rbs_synthesizer` contributed one), while the probe passes {#libraries_config_entries} —
    # reconstructed from config alone, WITHOUT building the RBS environment or loading any plugin. A project
    # whose plugins DO synthesise virtual RBS therefore produces a probe key that omits that entry, so the
    # probe simply misses and the full path takes over (sound: never a wrong hit, only a forgone fast lane).
    # Slot order is irrelevant — {Cache::Descriptor#to_canonical_hash} sorts configs by key.
    module RunCacheKey
      module_function

      RUN_DIAGNOSTICS_PRODUCER_ID = "analysis.run-diagnostics"

      # ADR-103 WD13 / issue #382 — the whole-run **effects sidecar**: the run's per-file effect
      # collections, keyed by {Effects::Identity.descriptor} (this key descriptor plus the vocabulary
      # version, the catalogue identity and the `effects:` digest) rather than by the descriptor above.
      #
      # A separate producer id, not a second section of the diagnostics entry, and that is the whole of
      # "the diagnostics slot is never invalidated by effects": the two slots cannot share a fate when they
      # do not share a file. It also keeps the ADR-87 boot-slim probe reading exactly the bytes it reads
      # today — it peeks `analysis.run-diagnostics` and finds a plain diagnostics array, whatever a
      # collecting run wrote elsewhere.
      RUN_EFFECTS_PRODUCER_ID = "analysis.run-effects"

      # #482 — the **serving** half of the sidecar, under the same effects identity: the propagated table,
      # the unit sources and the merged as-written superclass table. Everything a warm run reads, and
      # nothing else.
      #
      # It is a separate entry rather than a section of {RUN_EFFECTS_PRODUCER_ID} because the collections
      # blob is large in exactly the projects where warm latency matters — 6.9 MB and 0.71 s of `Marshal`
      # on gitlab `app lib`, against ~40 KB here — and a warm run consumes none of it. The collections
      # entry stays, read lazily by the paths that genuinely need per-file form (an ADR-46 recheck, the
      # fail-soft re-propagation), so a consumer this split did not anticipate loads the blob rather than
      # seeing an empty table.
      RUN_EFFECTS_TABLE_PRODUCER_ID = "analysis.run-effects-table"

      # The run-result producer's declared compaction budget (`Cache::Store#evict!` pass 2). Whole-project,
      # but unlike the `rbs.*` producers several generations can be live at once: the `paths` and `roots` key
      # slots mean one entry per analyzed-path SET x root list as written (#1559), so `rigor check` over the
      # whole project, over `lib`, and over a single file are three separate live generations, and `rigor
      # check` and `rigor check lib` are two even when `lib` is the configured `paths:`. 16 is a judgement call
      # sized for that churn; it is a cap on GENERATIONS, not on correctness — over-evicting here costs a
      # recompute, never a wrong answer. Measured 2026-07-25 against a real project's `.rigor/cache`: the cap
      # does bind (60 distinct path-set generations observed, differing in the `paths` slot alone), with no
      # evidence yet on how often an evicted generation is asked for again — see issue #151.
      GENERATION_CAP = 16

      # The effects sidecar's own compaction budget. One generation per (path set × effects identity), and
      # only a project that opted in writes any at all, so it is sized as the diagnostics cap's shadow: a
      # collecting project's path-set churn is the same churn, and over-evicting costs one recompute.
      EFFECTS_GENERATION_CAP = GENERATION_CAP

      # @param rbs_config_entries — the RBS-derived config slots
      #   (`rbs.libraries` [+ `rbs.virtual_rbs`]). nil on any failure so a malformed key disables the cache.
      # @param template_units_digest — #392 — the run's template-unit identity
      #   ({Analysis::TemplateUnits#digest}: every unit's source bytes + transform id + synthesis version).
      #   nil for a project whose plugins declare no `template_globs:`, which is every project today, and a
      #   nil contributes NO slot — so no existing key moves. A project that DOES have units produces a key
      #   the ADR-87 boot-slim probe (which loads no plugin and so passes nil) cannot reconstruct: the probe
      #   simply misses and the full path takes over, the same forgone-fast-lane trade the `rbs.virtual_rbs`
      #   slot already makes, and never a wrong hit.
      def descriptor(configuration:, files:, explain:, rbs_config_entries:, template_units_digest: nil)
        Cache::Descriptor.new(
          gems: Cache::RbsDescriptor.engine_gem_entries,
          dependencies: dependency_source_entries(configuration),
          configs: rbs_config_entries + engine_source_entries + lockfile_entries(configuration) +
                   collection_setup_hint_entries(configuration) + template_unit_entries(template_units_digest) +
                   shadow_harness_entries + [
                     config_entry("configuration", Marshal.dump(configuration.to_h)),
                     config_entry("ruby", running_ruby),
                     config_entry("engine",
                                  "#{Rigor::VERSION}:#{Cache::Descriptor::SCHEMA_VERSION}:#{explain}"),
                     config_entry("paths", files.sort.join("\n"))
                   ]
        )
      rescue StandardError
        nil
      end

      # The Ruby running Rigor. {Inference::VersionGuard} decides `RUBY_VERSION >= "4.1"` by it and
      # {Environment::RubyLibraryRoots} reads its library, so a result computed on Ruby 4.0 is not one for 4.1.
      # Shared with {Cache::IncrementalSnapshot.fingerprint}.
      def running_ruby = "#{RUBY_ENGINE} #{RUBY_VERSION}"

      # #1559 — the run-result key's analysis ROOTS, as the run was given them. The `paths` slot holds only the
      # files the roots expand to, so `check lib extra` with `extra` missing and `check lib` shared a key while
      # only the first prints `extra:1:1: warning: no such file or directory (skipped)`, which changes the exit
      # code under `--fail-on=warning`. The roots are kept in the order and spelling written, not normalised: a
      # missing root is reported as written (`./extra` is not `extra`), and the order of the roots is the order
      # the diagnostics come out in, so two runs that differ only in either are two slots (a forgone hit, never a
      # wrong one). The one exception is the string TAG (#3486): bytes are kept, only the encoding label is
      # retagged to UTF-8 when the bytes are valid UTF-8, so the probe's raw argv and the runner's expanded
      # roots — the same spellings apart from their tags — share the slot they wrote.
      #
      # Added to the DIAGNOSTICS key only. The ADR-103 effects sidecar derives its identity from {#descriptor}
      # without it: the effect table is a function of the analysed files, and no path-error row reaches it.
      # The `--incremental` slot builds its own, normalised, roots entry ({IncrementalRunSlot}).
      #
      # @param descriptor — a {#descriptor} result (nil passes through, so a disabled cache stays disabled).
      def with_roots(descriptor, roots)
        return nil if descriptor.nil?

        # Issue #3486 (review) — Marshal distinguishes string tags, so a locale-tagged root and its
        # UTF-8 retag keyed differently and every non-UTF-8-locale run missed the slot it wrote.
        # Normalizing here keeps the probe's raw argv and the runner's expanded roots on one key.
        normalized = Array(roots).map { |root| PathExpansion.normalize_path_encoding(root) }
        entry = config_entry("roots", Marshal.dump(normalized))
        Cache::Descriptor.new(
          gems: descriptor.gems, dependencies: descriptor.dependencies, plugins: descriptor.plugins,
          configs: descriptor.configs + [entry]
        )
      end

      # #392 — the `template-units` slot; a nil digest (no plugin claimed a template glob) adds none.
      def template_unit_entries(digest)
        digest.nil? ? [] : [config_entry("template-units", digest)]
      end

      # ADR-116 WD5 — a run under `RIGOR_SHADOW_RULE_WALK` compares every table and rule collector with its
      # legacy oracle, and a divergence is a row of the result. Keying on it keeps a warm hit from answering
      # for a run the harness never checked, and a divergence row from replaying into a run without it. No
      # slot with the harness off, so no existing key moves.
      def shadow_harness_entries
        identity = ShadowHarness.cache_identity
        identity.nil? ? [] : [config_entry("shadow-harness", identity)]
      end

      # Issue #285 — the `engine` slot above pins the engine by VERSION, which identifies the source only
      # for a released gem. A checkout (a contributor's, or a `bundle add rigor, github:` clone) gets one
      # extra slot carrying a digest of the engine's own source, so editing `lib/rigor/inference/*.rb` no
      # longer replays the pre-edit diagnostics out of a warm cache. A released install adds NO entry, so
      # its key — and its hit rate — are exactly what they were.
      #
      # {Cache::EngineSource::Unavailable} is left to propagate into `descriptor`'s rescue, which disables
      # the cache for the run: an engine we cannot identify must not be keyed by its version alone.
      def engine_source_entries
        Cache::EngineSource.key_config_entries
      end

      # Issue #564 — the two dependency lockfiles, BY CONTENT. Both are inputs to the run's diagnostics and
      # neither was represented in the key: the locked gem set decides which bundle-shipped `sig/` dirs and
      # which `rbs_collection` dirs load, which ADR-72 gem overlays apply, what the ADR-82 WD9 missing-gem
      # constant index owns, and whether `rbs.coverage.missing-gem` fires at all. Editing a lockfile touches
      # no analyzed source and no `.rbs` file, so the `paths` slot, the `configuration` slot (which carries
      # the lockfile PATH, never its bytes) and the recorded dependency descriptor were all unchanged by a
      # `bundle add` — and a warm run replayed the pre-edit diagnostics in BOTH directions: an
      # `undefined-method` on `3.minutes` surviving the `bundle add activesupport` that licenses the overlay,
      # and the same call staying silent after the `bundle remove` that revokes it.
      #
      # A KEY slot rather than a dependency entry, because a dependency descriptor can only say "a file I
      # recorded changed": it cannot express a lockfile that did not exist when the entry was written and
      # does now, which is the `bundle init` / first-`bundle install` case.
      #
      # Content-only — the resolved PATH is deliberately not in the payload, so a checkout that moves (a CI
      # runner's workspace, a renamed directory) still hits with an identical lockfile.
      def lockfile_entries(configuration)
        bundler, collection = resolved_lockfile_paths(configuration)
        [lockfile_entry("bundler.lockfile", bundler), lockfile_entry("rbs_collection.lockfile", collection)]
      end

      # Issue #3030 — the `rbs.coverage.collection-not-installed` hint is a run-level row read off the working
      # directory (an `rbs_collection.yaml`, a gem_rbs_collection `_test/` layout), which neither the lockfile slot
      # nor the configuration covers: without this slot a warm run replayed the hint after the file went, or
      # missed it after the file came. No slot when there is no hint, so every other project keeps its key.
      def collection_setup_hint_entries(configuration)
        hint = collection_setup_hint(configuration)
        hint.nil? ? [] : [config_entry("rbs_collection.setup_hint", hint.to_s)]
      end

      # The hint {Analysis::Runner::DiagnosticAggregator} reports, read the same way. Shared with
      # {Cache::IncrementalSnapshot.fingerprint}.
      def collection_setup_hint(configuration)
        Environment::RbsCollectionDiscovery.missing_lockfile_hint(
          lockfile_path: configuration.rbs_collection_lockfile,
          auto_detect: configuration.rbs_collection_auto_detect
        )
      end

      # ADR-10 slice 3, issue #1814 — the `dependencies.source_inference` gems' `(name, version, mode)` rows, which the
      # walker's output depends on and no lockfile digest covers when the project has none or the gem sits beside the
      # bundle. Shared by this key and by {Cache::IncrementalSnapshot.fingerprint}, as the lockfiles are. A project
      # that lists no gem adds no row, so its key is what it was.
      def dependency_source_entries(configuration)
        DependencySourceInference::GemResolver.dependency_entries(configuration.dependencies)
      end

      # The one resolution of the two dependency lockfiles — `[bundler, rbs_collection]`, each a Pathname or nil
      # — shared by this key and by {Cache::IncrementalSnapshot.fingerprint} so the two caches identify the gem
      # set by the same files (issue #1532): `bundler.lockfile:` / `rbs_collection.lockfile:` and auto-detection.
      def resolved_lockfile_paths(configuration)
        [
          Environment::LockfileResolver.resolve_lockfile_path(
            lockfile_path: configuration.bundler_lockfile, auto_detect: configuration.bundler_auto_detect
          ),
          Environment::RbsCollectionDiscovery.resolve_lockfile_path(
            lockfile_path: configuration.rbs_collection_lockfile,
            auto_detect: configuration.rbs_collection_auto_detect
          )
        ]
      end

      # `nil` — no lockfile resolves — is itself part of the identity, so it carries its own sentinel rather
      # than dropping the slot: "absent" and "present but empty" must not key the same.
      ABSENT_LOCKFILE = "\0absent"

      def lockfile_entry(key, path)
        config_entry(key, path.nil? ? ABSENT_LOCKFILE : Cache::FileDigest.hexdigest(path.to_s))
      end

      def config_entry(key, payload)
        Cache::Descriptor::ConfigEntry.new(key: key, value_hash: Digest::SHA256.hexdigest(payload))
      end

      # The `rbs.libraries` config slot reconstructed from configuration alone — byte-identical to the
      # loader's `RbsDescriptor.libraries_entry(loader.libraries)` because `Environment.for_project` merges
      # exactly {Environment::BaseLibraries.resolve} — `DEFAULT_LIBRARIES + config.libraries` + the collection lockfile
      # stdlib entries (issue #2946), uniq — into `loader.libraries`, plus the
      # `Environment::RequiredFeatures` tokens the run's source activates (issue #1700). Those are left out
      # here: reading every source file would cost the boot-slimming probe the time it exists to save, and a
      # project that requires a gated feature then only misses this probe, never hits a wrong slot.
      def libraries_config_entries(configuration)
        merged = Environment::BaseLibraries.resolve(
          configuration.libraries,
          rbs_collection_lockfile: configuration.rbs_collection_lockfile,
          rbs_collection_auto_detect: configuration.rbs_collection_auto_detect
        )
        [Cache::RbsDescriptor.libraries_entry(merged)]
      end
    end
  end
end
