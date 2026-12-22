# frozen_string_literal: true

require_relative "environment"
require_relative "inference/project_patched_scanner"
require_relative "plugin"
require_relative "plugin/loader"
require_relative "plugin/services"
require_relative "reflection"
require_relative "type/combinator"

module Rigor
  # Shared construction of the project environment for every command that types against the project WITHOUT
  # driving a full {Analysis::Runner}: the single-shot probes (`type-of`, `type-scan`, `trace`, `annotate`) and
  # the `sig-gen` generator / observation collector. Each of these answers "what does the engine see here?" for
  # a hand-picked file, position or class, so the type universe they read MUST match the one `rigor check`
  # analyses against — otherwise the command reports, or declines to emit, against a universe the real run never
  # had.
  #
  # Two gaps this closes, both the same shape:
  #
  # - The probes historically built their environment with `Environment.for_project(libraries:,
  #   signature_paths:)` only — no plugin registry, no `source_files:`. The `source_rbs_synthesizer` plugin hook
  #   (ADR-32 / ADR-93's auto-wired `rigor-rbs-inline`) therefore never ran there, so a class whose only
  #   signature comes from an inline `#: () -> void` annotation typed as `Dynamic[top]` under a probe while
  #   `check` resolved it through the synthesized RBS. That divergence misattributed a dispatch tier during the
  #   #162 transitive-void design pass (see the 2026-07-19 addendum in
  #   docs/adr/100-static-diagnostic-family-and-void-origins.md).
  # - Neither the probes nor `sig-gen` passed the dependency-discovery axes — the `rbs collection` lockfile, the
  #   bundle's per-gem `sig/`, the Gemfile.lock gating them — that `check` reads straight off the same
  #   configuration. On a Rails project with `rbs collection install` run, `sig-gen` therefore could not see
  #   `ActiveRecord::Base` at all, and its superclass-without-RBS skip guard declined to emit every model
  #   (issue #821). The advice the guard prints — install the collection — had no effect, because the command
  #   never looked at it.
  #
  # {.dependency_discovery_options} is the single spelling of those axes; `Runner`'s build path
  # (`Analysis::Runner::PoolCoordinator#build_runner_environment`), the worker session and the LSP project
  # context read it too, so a new axis cannot be added to `check` and silently missed here.
  #
  # A non-`check` command legitimately simplifies in two places: no synthesis-failure reporter (there is no
  # diagnostic pipeline) and no synthesis cache store (a single-position probe recomputes cheaply). Plugin
  # loading itself matches check — same `.rigor.yml` `plugins:` config, same ADR-93 auto-wire (already applied
  # by `Configuration.load`), same `enabled:` / `require_magic_comment` semantics via `Plugin::Loader.load`.
  #
  # Fail-soft is the invariant: a project with no plugins, an unresolvable plugin gem, or any error during the
  # plugin-aware build degrades — never crashes. `Plugin::Loader` already isolates per-entry load failures onto
  # the registry; the `rescue` here is the belt-and-suspenders around anything the loader or the plugin-aware
  # env build itself might raise.
  module ProjectEnvironment
    module_function

    # Builds the plugin-aware, dependency-aware {Rigor::Environment} a non-`check` command works against.
    #
    # @param configuration — the loaded project configuration (already carries the
    #   ADR-93 auto-wired `rigor-rbs-inline` entry when the library is resolvable).
    # @param source_files — the file(s) the command inspects. Threaded so each loaded plugin's
    #   `source_rbs_synthesizer` runs over them at env-build time; an empty list contributes no synthesized RBS.
    # @param feature_sources — path => source text the required-feature scan reads in place of that file (an
    #   editor buffer bound with `--tmp-file` / `--instead-of`).
    # @param project_patched_methods — the `pre_eval:` registry. Defaults to the configuration's own (see
    #   {.project_patched_methods}), so every probe command (`type-scan`, `trace`, `annotate`, `sig-gen`) types a
    #   patched method as `rigor check` does (issue #1895); `type-of` passes its buffer-aware one. An explicit
    #   nil keeps the unpatched universe.
    def build(configuration:, source_files:, feature_sources: {},
              project_patched_methods: ProjectEnvironment.project_patched_methods(configuration))
      features = required_features(configuration, source_files, sources: feature_sources)
      Environment.for_project(
        project_patched_methods: project_patched_methods,
        libraries: configuration.libraries,
        signature_paths: configuration.signature_paths,
        plugin_registry: load_plugin_registry(configuration),
        source_files: source_files,
        required_features: features,
        **dependency_discovery_options(configuration)
      )
    rescue Environment::CoreRootError
      # Issue #2517 — an unusable selected core is the user's to fix, never a reason to type against the default.
      raise
    rescue StandardError
      bare(configuration, features)
    end

    # The environment of an already built {Analysis::ProjectScan}: the scan's plugin registry, dependency-source
    # index, synthetic-method index and patched-method registry beside the configuration's libraries, signature
    # paths and dependency-discovery axes, which is what `Analysis::Runner#run` builds for itself. The language
    # server's one environment per world is built here.
    #
    # @param required_features — the {Environment::RequiredFeatures} set the caller scanned.
    def for_scan(configuration, project_scan, cache_store, required_features)
      Environment.for_project(
        libraries: configuration.libraries,
        signature_paths: configuration.signature_paths,
        cache_store: cache_store,
        plugin_registry: project_scan.plugin_registry,
        dependency_source_index: project_scan.dependency_source_index,
        synthetic_method_index: project_scan.synthetic_method_index,
        project_patched_methods: project_scan.project_patched_methods,
        required_features: required_features,
        **dependency_discovery_options(configuration)
      )
    end

    # The patched-method registry `rigor check` types against for the project's `pre_eval:` files. It depends
    # on those files alone, so it is built by the same {Inference::ProjectPatchedScanner} the Runner's project
    # pre-pass calls, over the same resolved `configuration.pre_eval` entries (glob-expanded at config load,
    # missing files skipped), without the pre-pass's plugin load / `#prepare` / dependency-source work. An
    # editor `buffer` is honoured, so a `--tmp-file` edit of a pre_eval file is read in flight. Nil when the
    # project lists no `pre_eval:` entry, so a project without one stays byte-identical. Fail-soft.
    def project_patched_methods(configuration, buffer: nil)
      return nil if configuration.pre_eval.empty?

      existing = configuration.pre_eval.select { |path| File.file?(path) }
      Inference::ProjectPatchedScanner.scan(existing, buffer: buffer, target_ruby: configuration.target_ruby).registry
    rescue StandardError
      nil
    end

    # Issue #1700 — the {Environment::RequiredFeatures} the environment gates on: the configured paths plus
    # `extra_files` (the file a probe inspects, which may lie outside them), the same set `rigor check` scans
    # whichever files it is given, so a position types as `rigor check` types it.
    def required_features(configuration, extra_files = [], sources: {})
      Environment::RequiredFeatures.for_configuration(configuration, extra_files, sources: sources)
    end

    # The required-feature scan's view of an editor buffer (`--tmp-file` / `--instead-of`): its logical path
    # read from its physical file. Empty without a buffer or when the file cannot be read.
    def buffer_sources(buffer)
      return {} if buffer.nil?

      { buffer.logical_path => File.binread(buffer.physical_path) }
    rescue SystemCallError
      {}
    end

    # The dependency-discovery axes `check` reads off the configuration, as a keyword hash. Extracted so the
    # list lives in one place: every command that types against the project's real dependencies passes exactly
    # these, and adding an axis to `Environment.for_project` means adding it here once.
    #
    # Issue #2517 — `core_root:` rides here too although it is not discovered: it is the other half of the RBS
    # universe `check` reads off the configuration, and every site that builds one already passes this hash.
    def dependency_discovery_options(configuration)
      {
        core_root: configuration.core_root,
        paths: configuration.paths,
        exclude_patterns: configuration.exclude_patterns,
        exclude_base: configuration.exclude_base,
        bundler_bundle_path: configuration.bundler_bundle_path,
        bundler_auto_detect: configuration.bundler_auto_detect,
        bundler_lockfile: configuration.bundler_lockfile,
        rbs_collection_lockfile: configuration.rbs_collection_lockfile,
        rbs_collection_auto_detect: configuration.rbs_collection_auto_detect
      }
    end

    # Loads the project's configured plugins the same way the plugin-inspection commands (`rigor plugins`,
    # `rigor doctor`) do: a `Plugin::Services` with no cache store (these commands recompute) driving
    # `Plugin::Loader.load`. Returns `nil` — so `Environment.for_project` skips the plugin tier entirely — when
    # the project declares no plugins.
    def load_plugin_registry(configuration)
      return nil if configuration.plugins.empty?

      services = Plugin::Services.new(
        reflection: Reflection,
        type: Type::Combinator,
        configuration: configuration,
        cache_store: nil
      )
      registry = Plugin::Loader.load(configuration: configuration, services: services)
      run_plugin_prepare(registry)
      registry
    end

    # `Analysis::WorkerSession#run_plugin_prepare` runs every plugin's `#prepare(services)` before the real
    # `check` pipeline reads `services.fact_store` — an ADR-9 fact published there (#921's `:factory_index`,
    # `rigor-activerecord`'s `:model_index`, …) is otherwise invisible. The probe commands built on
    # {ProjectEnvironment} share the same plugin registry and the same `read_fact` call sites, so they need
    # the same step; skipping it made every cross-plugin fact silently read nil under `type-of` / `annotate`
    # / `trace` / `sig-gen` even once a plugin published it correctly. Per-plugin `rescue` keeps one plugin's
    # `#prepare` failure from costing the rest — the probes have no diagnostic pipeline to report it through,
    # so it is swallowed the same way the rest of this module fails soft.
    def run_plugin_prepare(registry)
      return if registry.nil? || registry.empty?

      registry.plugins.each do |plugin|
        plugin.prepare(plugin.services)
      rescue StandardError
        next
      end
    end

    # The first fail-soft floor: no plugin tier and no synthesized RBS, but still the project's own dependency
    # sources — dropping those is what issue #821 was, so a plugin-loading failure must not cost them.
    def bare(configuration, features = required_features(configuration))
      Environment.for_project(
        libraries: configuration.libraries,
        signature_paths: configuration.signature_paths,
        required_features: features,
        **dependency_discovery_options(configuration)
      )
    rescue Environment::CoreRootError
      raise
    rescue StandardError
      minimal(configuration, features)
    end

    # The last floor: RBS core plus the project's own signature paths, which cannot fail on anything outside
    # the project itself. The core is still the selected one (issue #2517): a floor that dropped it would type
    # the project against APIs its Ruby does not have.
    def minimal(configuration, features = [])
      Environment.for_project(
        libraries: configuration.libraries,
        signature_paths: configuration.signature_paths,
        required_features: features,
        core_root: configuration.core_root
      )
    end
  end
end
