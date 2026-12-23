# frozen_string_literal: true

require "rbs"

require_relative "../configuration_error"
require_relative "../type"
require_relative "../inference/rbs_type_translator"
require_relative "../builtins/imported_refinements"
require_relative "ancestor_capture"
require_relative "rbs_hierarchy"
require_relative "rbs_descendants"
require_relative "receiver_surface"
require_relative "member_consistency"
require_relative "inline_use_imports"
require_relative "inline_rbs_drops"
require_relative "inline_generic_params"
require_relative "required_features"
require_relative "gated_signature_guard"
require_relative "gated_signature_plan"
require_relative "deferred_signature_plan"
require_relative "vendored_signature_plan"
require_relative "ruby_library_roots"
require_relative "core_root"
require_relative "definition_build_clock"
require_relative "unreadable_signature"
require_relative "../rooted_glob"
require_relative "../typing_state"

module Rigor
  class Environment
    # Loads RBS class declarations and method definitions from disk and exposes them to the inference engine
    # in a small, stable surface.
    #
    # Slice 4 phase 1 only enabled the RBS *core* signatures shipped with the `rbs` gem (`Object`, `Integer`,
    # `String`, `Array`, ...). Phase 2a adds opt-in stdlib library loading (`pathname`, `json`, `tempfile`,
    # ...) and arbitrary-directory signature loading (typically the project's local `sig/` tree). Both are
    # off by default on `RbsLoader.default` so the core-only fast path stays cheap; project-aware loading is
    # opted into through {Environment.for_project} or by constructing a custom loader.
    #
    # The default instance is shared across the process: building the core RBS environment costs hundreds of
    # milliseconds and the data is read-only. The shared instance is frozen, but holds a mutable state hash
    # for lazy memoization of the heavy `RBS::Environment` and `RBS::DefinitionBuilder` -- the user-visible
    # API stays purely functional.
    #
    # See docs/internal-spec/inference-engine.md for the binding contract.
    # rubocop:disable-next Metrics/ClassLength
    class RbsLoader
      include ReceiverSurface
      prepend DefinitionBuildClock

      # ADR-129 G4 — keyed on the class name, answered from the loader's RBS environment (or, for `class_known?`, the
      # known-name set cached for it), fixed for the loader's lifetime. `@state` is not declared: beside its lazy
      # derivations it holds warn-once flags and failure counters.
      TypingState.memo_field(self, :@instance_definition_cache, :@singleton_definition_cache, :@class_known_cache,
                             :@receiver_surface_cache,
                             reason: "keyed on the class name; a function of the loader's RBS environment")

      # Buffer name stamped on the `module` declarations synthesized by {.synthesize_missing_namespaces}.
      # Re-read off the built env by {#synthesized_namespaces} so the analysis layer can surface an `:info`
      # diagnostic naming the project's malformed-RBS namespaces — robust across the marshalled env cache,
      # since the sentinel rides along on each synthetic declaration's location.
      SYNTHETIC_NAMESPACE_BUFFER = "(rigor: synthesized namespaces)"

      # Buffer name stamped on the stub `class` / `module` declarations synthesized by
      # {.stub_missing_referenced_types} for types the project's RBS references but no loaded signature
      # declares. {#synthesized_stub_types} reads them back off the built env (so the answer survives the
      # marshalled env cache), and {#synthesized_type_names} folds them together with the namespace stubs
      # into the set {MethodDispatcher} resolves to `Dynamic[Top]` (no false `call.undefined-method`).
      SYNTHETIC_STUB_BUFFER = "(rigor: synthesized stub types)"

      # The buffer name `Cache::RbsEnvironmentMarshalPatch` reconstructs every `RBS::Location` behind on a
      # cache HIT. Never a real path, so it must never be reported as one (issue #696).
      CACHED_LOCATION_BUFFER_NAME = "<cached>"

      # Issue #527 — the two directory trees whose `.rbs` files ARE Ruby's own surface: the `rbs` gem's
      # `core/` and its bundled `stdlib/` repository. {#core_stdlib_classes} tests a declaration's file
      # against them. Resolved once at load time, on the main Ractor: reading these constants walks a
      # chain of non-`Ractor.shareable?` module constants and raises `Ractor::IsolationError` inside a
      # worker (see {#prewarm}). Empty when the rbs version in use does not expose them, which switches
      # the feature off rather than widening it.
      CORE_STDLIB_ROOTS = begin
        [::RBS::EnvironmentLoader::DEFAULT_CORE_ROOT, ::RBS::Repository::DEFAULT_STDLIB_ROOT]
          .compact.map { |root| "#{root}/".freeze }.freeze
      rescue StandardError
        [].freeze
      end.freeze

      # Cap on how many quarantined `signature_paths:` files {#warn_about_quarantined_signatures} lists by name
      # before collapsing the tail to "… and N more" — a broken generator can emit many, and a wall of parse
      # errors buries the signal.
      QUARANTINE_WARN_LIMIT = 10

      # ADR-129 WD1 — a Frame: {.with_core_root} installs the core root for one environment build and restores the
      # previous one on the way out. It changes answers (a loader built under it reads a different `core/`), and the
      # installed value is a {CoreRoot.validate!}d frozen String or nil. Per thread (per fiber), so a concurrent build
      # on another thread keeps its own.
      CORE_ROOT = TypingState.frame(
        :rbs_core_root,
        reason: "installed per environment build by with_core_root; selects the core/ directory every loader of the " \
                "build reads (a validated absolute path, or nil for the rbs gem's own)",
        # G1′: the build installs the core root and reads it, and every analysing entry point builds the environment
        # before anything types ({Environment.for_project}, `eager:`; #2883), so no `type_of` reads it.
        typing_never_reads: true
      )
      private_constant :CORE_ROOT

      class << self
        # Issue #1902 — the fixed total order that picks ONE detail tuple for a class out of several: its two
        # sides in {#report_definition_build_failure}, or a fresh and a replayed record in
        # {Analysis::Runner::PoolCoordinator}. Content-only (the tuple carries no side), so both places choose
        # the same tuple from the same candidates, whatever order those candidates arrived in.
        def definition_build_detail_order(detail)
          _, error_class, member, buffers, unresolved = detail
          [error_class.to_s, member.to_s, Array(buffers).map(&:to_s), Array(unresolved).map(&:to_s)]
        end

        def default
          @default ||= new.freeze
        end

        # Used by tests to discard the cached default loader; production code MUST NOT call this. The shared
        # loader holds a several-MB RBS::Environment, so dropping it during a normal run wastes the cost of
        # rebuilding it.
        def reset_default!
          @default = nil
        end

        # Builds an `RBS::Environment` from explicit `libraries` and `signature_paths`. Stateless surface so
        # the v0.0.9 {Cache::RbsEnvironment} producer can build an env on cache miss without holding a loader
        # instance, and the instance-side {#build_env} delegates here so the implementation stays
        # single-rooted.
        #
        # Vendored gem stubs (`data/vendored_gem_sigs/<gem>/`) are loaded on top of `signature_paths` so the
        # per-gem RBS bundled with Rigor itself is in scope for every analysis run. The gem stubs are
        # intentionally read-only and appended LAST so user-supplied `signature_paths` win on name conflicts.
        #
        # @param project_signature_paths — issue #2422 — the project's own `signature_paths:` (not the collection,
        #   gem or plugin directories also on `signature_paths`): a plugin member another source declares composes
        #   with it as an overload unless that source is the project's own ({DeferredSignaturePlan}).
        # @param core_root — issue #2517 — a validated {CoreRoot} directory loaded in place of the `rbs` gem's
        #   `core/`, or nil for the default core.
        # @param subordinate_signature_paths — issue #2978 — the subset of `signature_paths` that loads right after
        #   the other `signature_paths` files and stands down member by member to them ({.add_project_signatures}).
        # @param library_signature_paths — issues #3030 / #3044 — the subset of `signature_paths` that are `rbs
        #   collection` gem directories or bundled gems' `sig/`, read by {.project_sig_files}' library rule.
        def build_env_for(libraries:, signature_paths:, virtual_rbs: [], deferred_signature_paths: [], # rubocop:disable Metrics/ParameterLists
                          project_signature_paths: [], core_root: nil, subordinate_signature_paths: [],
                          library_signature_paths: [])
          inputs = [signature_paths, virtual_rbs, deferred_signature_paths, project_signature_paths,
                    subordinate_signature_paths, library_signature_paths]
          with_core_root(core_root) { build_env_from(libraries, inputs) }
        end

        # Issue #2517 — the core root {.library_loader} builds every loader of one environment build against. Held
        # for the build rather than threaded through each attempt, because every trial and fallback of
        # {.build_env_from} must read the same core, and a parameter missed on one of them would build that attempt
        # against the default core without a sign. Thread-local, so a concurrent build on another thread keeps its
        # own.
        def with_core_root(core_root, &)
          TypingState.current.with(CORE_ROOT, core_root, &)
        end

        def build_env_from(libraries, inputs)
          env, gated_dirs = whole_gated_attempt(libraries, inputs)
          return env if gated_dirs.empty?

          # Issue #1700 — a {RequiredFeatures}-gated directory joined; keep it whole only if it does not cost the
          # environment anything ({.gated_failures}).
          failed, quarantined = env ? gated_failures(env, gated_dirs, inputs) : [[], 1]
          return env if failed.empty? && quarantined.zero?

          tokens = gated_dirs.map { |dir| RequiredFeatures.token(RequiredFeatures.feature_for_dir(dir)) }
          fallback, = build_env_attempt(libraries.reject { |library| tokens.include?(library.to_s) }, *inputs)
          partial = partial_gated_env(libraries, inputs, gated_dirs, fallback, failed)
          return partial if partial

          trouble = failed.size + quarantined
          return fallback if env.nil?

          gated_trouble(fallback, gated_dirs, inputs) < trouble ? fallback : env
        end

        # The first attempt, with every activated gated directory whole. rbs 3.x validates a class's generic
        # parameters and kind as each declaration is inserted, so a project `class Prime[T]` or `module Prime`
        # raises out of this build where rbs 4.x lets the trial find it; with a gated directory active that is
        # the directory's cost, not the environment's, and the build answers nil for the planned builds to
        # replace. Without one the error is the environment's own and propagates as before.
        def whole_gated_attempt(libraries, inputs)
          build_env_attempt(libraries, *inputs)
        rescue ::RBS::BaseError
          gated_dirs = loadable_gated_dirs(libraries, library_loader(libraries).last)
          raise if gated_dirs.empty?

          [nil, gated_dirs]
        end

        # Issue #1713 — the directory less what clashes ({GatedSignaturePlan}), planned against `fallback`, the
        # environment without it. A plan whose trial build still fails for some gated type is re-planned once
        # with each such type shelled — standing down as a whole — and nil is returned when that fails too, so the
        # caller falls back to the whole directory standing down. Every input is one the env-cache key covers.
        #
        # @param failed — the gated types the whole directory failed to build for.
        def partial_gated_env(libraries, inputs, gated_dirs, fallback, failed)
          roots = gated_dirs.map { |dir| gated_dir_root(dir) }
          plan = GatedSignaturePlan.build(roots, fallback)
          if plan.changed
            env = gated_plan_attempt(libraries, inputs, plan)
            failed, quarantined = env ? gated_failures(env, gated_dirs, inputs) : [failed, 0]
            return env if env && failed.empty? && quarantined.zero?
          end
          return nil if failed.empty?

          plan = GatedSignaturePlan.build(roots, fallback, failed.to_set { |name| name.to_s.delete_prefix("::") })
          env = gated_plan_attempt(libraries, inputs, plan)
          return nil if env.nil?

          failed, quarantined = gated_failures(env, gated_dirs, inputs)
          env if failed.empty? && quarantined.zero?
        end

        # A planned build is a candidate, never a requirement: one that raises leaves the caller's fallback.
        def gated_plan_attempt(libraries, inputs, plan)
          build_env_attempt(libraries, *inputs, gated_plan: plan).first
        rescue ::RBS::BaseError
          nil
        end

        def gated_dir_root(dir)
          Pathname(File.join(VENDORED_GEM_SIGS_ROOT, dir))
        end

        # One environment build ({.build_env_for}'s body before the issue #1700 trial). Returns the environment
        # and the gated vendored directories it loaded.
        #
        # @param gated_plan — issue #1713 — a {GatedSignaturePlan} loaded in place of the gated directories: its
        #   kept declarations where the directories would have loaded, its shells after the project's signatures.
        #
        # Issue #2470 — re-made without each {VendoredSignaturePlan} taker the attempt quarantined
        # ({.quarantined_takers}), so a vendored member stands down only to a file the env keeps. Each round adds
        # at least one file to the excluded set, and a round that adds none returns, so the loop ends.
        def build_env_attempt(libraries, *inputs, gated_plan: nil)
          excluded = Set.new
          loop do
            env, gated_dirs, plan = planned_env_attempt(libraries, *inputs, gated_plan: gated_plan,
                                                                            vendored_excluded: excluded)
            dropped = quarantined_takers(env, plan)
            return [env, gated_dirs] if dropped.empty? || dropped.subset?(excluded)

            excluded |= dropped
          end
        end

        # One {.build_env_attempt} round, which also returns its {VendoredSignaturePlan}.
        #
        # @param vendored_excluded — signature files the vendored plan is made without.
        def planned_env_attempt(libraries, signature_paths, virtual_rbs, deferred_signature_paths, # rubocop:disable Metrics/ParameterLists
                                project_signature_paths = [], subordinate_signature_paths = [],
                                library_signature_paths = [], gated_plan: nil, vendored_excluded: Set.new)
          libraries = libraries_without_shadowed_bigdecimal_math(libraries)
          rbs_loader, loaded_libraries = library_loader(libraries)
          gated_dirs = loadable_gated_dirs(libraries, loaded_libraries)
          # Project `signature_paths:` are loaded per-file by {.add_project_signatures} AFTER `from_loader`,
          # NOT added to the loader here: `RBS::Environment.from_loader` parses every added file all-or-nothing,
          # so one unparseable user `.rbs` raises `RBS::ParsingError` and collapses the WHOLE env to nil (every
          # type-of query then degrades to `Dynamic[top]` — the "sig looks harmful" failure of the 2026-07-06
          # mastodon coverage note). Per-file loading quarantines the broken file instead. Vendored / core-overlay
          # sigs are Rigor-shipped and trusted, so they stay on the loader's fast batch path.
          project_files = project_sig_files(signature_paths, library_signature_paths)
          undeferred_files = project_files - project_sig_files(deferred_signature_paths)
          env, vendored_plan = bundled_env(rbs_loader, loaded_libraries, gated_plan ? [] : gated_dirs,
                                           undeferred_files, vendored_excluded)
          gated_plan&.leading&.each { |source| add_parsed_decls(env, *source) }
          # Issue #1075 — decided from the inputs before either side enters `env`: the consistency rule may
          # stand the `.rbs` member down, and that has to happen before its file is added.
          # Issue #2422 — a bundled plugin's deferred files are not the project's: they never take part in the
          # inline-vs-`.rbs` consistency rule, and stand down to an inline member like to any other source.
          consistency = member_consistency_for(undeferred_files, virtual_rbs)
          add_project_signatures(env, signature_paths, deferred_signature_paths,
                                 standdowns: consistency.signature_standdowns,
                                 subordinate_paths: subordinate_signature_paths,
                                 library_paths: library_signature_paths)
          gated_plan&.shells&.each { |source| add_parsed_decls(env, *source) }
          # Issue #928 — the capability-role catalog goes in AFTER the project's own signatures, per
          # declaration, so a project that already declares one of these interface names keeps its own
          # (`add_capability_role_signatures`). The rest of the bundled RBS cannot be ordered that way (it
          # is what `from_loader` builds the env FROM), which is why a colliding project file is quarantined
          # instead — and losing a whole `sig/` file to a name as ordinary as `_Closable` is exactly what
          # shipping a top-level interface catalog would otherwise cost.
          add_capability_role_signatures(env)
          # Issues #824 / #1075 — every member a `.rbs` file also declares was ranked above; the inline side of
          # each pair the `.rbs` won stands down here ({.add_virtual_rbs}), so the two never collide.
          add_virtual_rbs(env, virtual_rbs, inline_standdowns: consistency.inline_standdowns)
          # Issues #610 / #2422 — the plugins' files last, so each is planned against every other source.
          add_plugin_signatures(env, deferred_signature_paths, project_signature_paths, virtual_rbs)
          synthesize_missing_namespaces(env)
          # Issue #777 — resolve-time backstop: also unload colliding PROJECT buffers (class-vs-module /
          # constant redeclarations against bundled RBS). Virtual culprits are preferred when both appear.
          env, resolved = resolve_quarantining_virtual_collisions(env, virtual_rbs, project_files: project_files)
          env, resolved = InlineGenericParams.reconcile(env, resolved, virtual_rbs) # #3812, after the quarantines
          [stub_missing_referenced_types(env, resolved, project_files), gated_dirs, vendored_plan]
        end

        # Issue #2470 — the {VendoredSignaturePlan} takers `env` does not hold: a file the build quarantined after a
        # vendored member stood down to it (a `DuplicatedDeclarationError`, a class-vs-module clash). The answer reads
        # only the build's inputs, so a cold, a warm and a `--no-cache` run agree.
        def quarantined_takers(env, plan)
          return Set.new if plan.takers.empty? || env.nil?

          buffers = loaded_signature_buffers(env)
          return Set.new if buffers.nil?

          present = buffers.to_set { |buffer| buffer.name.to_s }
          plan.takers.reject { |file| present.include?(file) }.to_set
        end

        # The environment of the loader's libraries and the Rigor-shipped signatures. Issue #2470 — a vendored
        # directory with a member a `signature_files` file also declares loads from its {VendoredSignaturePlan},
        # right after the batch, instead of whole on it.
        def bundled_env(rbs_loader, loaded_libraries, gated_dirs, signature_files, excluded)
          loaded_library_names = loaded_libraries.to_set(&:to_s)
          plan = vendored_signature_plan(loaded_library_names, signature_files, excluded)
          add_bundled_signatures(rbs_loader, loaded_library_names, gated_dirs, planned: plan.dirs)
          env = unload_upstream_core_shims(RBS::Environment.from_loader(rbs_loader), rbs_loader)
          plan.sources.each { |source| add_parsed_decls(env, *source) }
          [env, plan]
        end

        # Issue #2422 — {.add_deferred_signatures} over the plugins' files, with the buffer names of the project's
        # own signature sources, which a plugin member stands down to rather than composing with: its
        # `signature_paths:` files and its inline RBS.
        def add_plugin_signatures(env, deferred_signature_paths, project_signature_paths, virtual_rbs)
          own = project_sig_files(project_signature_paths) | virtual_rbs.to_set { |name, _| name.to_s }
          add_deferred_signatures(env, project_sig_files(deferred_signature_paths), own)
        end

        # An `RBS::EnvironmentLoader` with every library of `libraries` that resolves added, and those libraries.
        def library_loader(libraries)
          core_root = TypingState.current[CORE_ROOT]
          rbs_loader = core_root ? RBS::EnvironmentLoader.new(core_root: Pathname(core_root)) : RBS::EnvironmentLoader.new
          # Issue #1700 — a `RequiredFeatures` token names a gated vendored directory, never an RBS library.
          loaded_libraries = libraries.select do |library|
            next false if RequiredFeatures.feature_of_token(library)

            rbs_loader.has_library?(library: library, version: nil)
          end
          loaded_libraries.each do |library|
            rbs_loader.add(library: library, version: nil)
          end
          [rbs_loader, loaded_libraries]
        end

        # Issue #1700 — what loading the gated vendored `dirs` costs `env`: each type they declare whose instance
        # or singleton definition fails to build, plus each project signature file or inline-synthesized RBS
        # buffer quarantined for a duplicate declaration. A vendored copy joins signatures the project chose — its
        # own `sig/`, a `signature_paths:` entry, a gem's `sig/`, an `rbs collection` copy, plugin signatures,
        # inline RBS — and any clash with them (a member both declare, a class one side declares as a module,
        # a different superclass or generic arity) surfaces here as a failed definition or a quarantine, and
        # degrades the whole class to `Dynamic[top]` or drops the project's file. A trial build is the oracle
        # rather than a comparison of declarations because it answers exactly what RBS itself decides — an
        # overload continuation (`| ...`), a superclass written relative or absolute, a type parameter — with no
        # second reading of the rules to drift. It runs only when a gated directory joined, on an env-cache miss.
        def gated_trouble(env, dirs, inputs)
          failed, quarantined = gated_failures(env, dirs, inputs)
          failed.size + quarantined
        end

        # {.gated_trouble} split in two: the gated type names whose definitions fail, and the number of quarantined
        # signature sources that declare one. Issue #1713 re-plans against the first. `inputs` is
        # {.build_env_for}'s list: the signature paths, the virtual RBS, and (last) the library directories.
        def gated_failures(env, dirs, inputs)
          signature_paths, virtual_rbs = inputs
          type_names = gated_type_names(dirs)
          builder = RBS::DefinitionBuilder.new(env: env)
          failed = type_names.select do |type_name|
            entry = env.class_decls[type_name]
            next false if entry.nil?

            # rbs 4 validates the declarations' type parameters here (`GenericParameterMismatchError`), which
            # the definition builds below do not reach on their own.
            entry.type_params if entry.respond_to?(:type_params)
            builder.build_instance(type_name)
            builder.build_singleton(type_name)
            false
          rescue StandardError
            true
          end
          declares = gated_declaration_pattern(type_names)
          collided = collision_quarantined_project_signatures(env, signature_paths, inputs[5] || [])
          quarantined = collided.count do |file, _note|
            File.read(file).match?(declares)
          rescue SystemCallError, IOError, ArgumentError
            false
          end
          [failed, quarantined + quarantined_virtual_count(env, virtual_rbs, declares)]
        end

        # A `class` / `module` line declaring one of the gated types, by its last name segment. A quarantine is
        # counted only for a file that declares one, so a project whose other signature files were already
        # quarantined (a duplicated gem `sig/`) does not read every gated directory as costly and pay a second
        # build on each env-cache miss.
        def gated_declaration_pattern(type_names)
          segments = type_names.map { |name| Regexp.escape(name.name.to_s) }.uniq.join("|")
          /^\s*(?:class|module)\s+(?:::)?(?:[\w:]*::)?(?:#{segments})\b/
        end

        def gated_type_names(dirs)
          roots = dirs.map { |dir| gated_dir_root(dir) }
          names = roots.flat_map { |root| GatedSignatureGuard.type_names(root) }
          names.uniq.map { |name| ::RBS::TypeName.parse("::#{name}") }
        end

        def quarantined_virtual_count(env, virtual_rbs, declares)
          present = env.buffers.to_set(&:name)
          virtual_rbs.count do |name, content|
            !content.empty? && !present.include?(name) && content.match?(declares) && parseable_rbs?(content)
          end
        end

        # rbs ships `stdlib/bigdecimal/` and `stdlib/bigdecimal-math/` as two libraries, so
        # `Environment::DEFAULT_LIBRARIES` names both. But `RBS::EnvironmentLoader` resolves a library to an
        # INSTALLED GEM's `sig/` in preference to rbs's own `stdlib/` copy, and the `bigdecimal` gem has
        # shipped `sig/big_math.rbs` — declaring the very same `BigMath` module — since 4.0. On such a host
        # both declarations land in one environment, `RBS::DefinitionBuilder` raises
        # `DuplicatedMethodDefinitionError` on `BigMath.E`, and the WHOLE module silently degrades to
        # `Dynamic[top]` (issue #299) — every `BigMath` call, real method and typo alike, stops being
        # witnessed.
        #
        # `bigdecimal-math` is the entry to drop, not `bigdecimal`: the gem's copy is maintained alongside
        # the implementation, types `log10` / `log1p` / `expm1` / `tan` / `tanh` (which rbs's copy omits
        # outright), and accepts `real | BigDecimal` where rbs's accepts only `BigDecimal`. Dropping it is
        # therefore a strict typing gain, not a trade.
        #
        # Host-dependent by construction, and deliberately so: where `bigdecimal` resolves to rbs's own
        # `stdlib/bigdecimal/` (an older gem with no `sig/`, or no gem at all), nothing collides, nothing is
        # dropped, and `bigdecimal-math` still supplies `BigMath`.
        BIGDECIMAL_LIBRARY = "bigdecimal"
        private_constant :BIGDECIMAL_LIBRARY
        BIGDECIMAL_MATH_LIBRARY = "bigdecimal-math"
        private_constant :BIGDECIMAL_MATH_LIBRARY
        # The one basename that decides it: `BigMath` lives in `big_math.rbs` on both sides.
        BIG_MATH_SIG_BASENAME = "big_math.rbs"
        private_constant :BIG_MATH_SIG_BASENAME

        # @param libraries — the resolved library list, `DEFAULT_LIBRARIES` included.
        # @return the same list, minus `bigdecimal-math` when `bigdecimal` already brings
        #   `BigMath` in.
        def libraries_without_shadowed_bigdecimal_math(libraries)
          return libraries unless libraries.include?(BIGDECIMAL_LIBRARY) && libraries.include?(BIGDECIMAL_MATH_LIBRARY)
          return libraries unless bigdecimal_library_declares_big_math?

          libraries - [BIGDECIMAL_MATH_LIBRARY]
        end

        # Resolves `library: "bigdecimal"` on a THROWAWAY loader (never the one building the env) and reports
        # whether any directory it resolves to ships `big_math.rbs`. Fails soft to `false`: an unresolvable
        # library must not take the whole environment build down, and keeping both entries is the
        # pre-existing behaviour.
        def bigdecimal_library_declares_big_math?
          probe = ::RBS::EnvironmentLoader.new(core_root: nil)
          return false unless probe.has_library?(library: BIGDECIMAL_LIBRARY, version: nil)

          probe.add(library: BIGDECIMAL_LIBRARY, version: nil)
          shadowed = false
          probe.each_dir { |_source, dir| shadowed ||= dir.join(BIG_MATH_SIG_BASENAME).file? }
          shadowed
        rescue StandardError
          false
        end

        # Issue #1109 — the `rbs` gem (a `DEFAULT_LIBRARIES` entry, so in every run) ships the shims its
        # own Steep check needs under `sig/shims/`, and one of them reopens a core module: `enumerable.rbs`
        # prepends a `(2) -> Enumerator[[Elem, Elem], void]` overload to `Enumerable#each_slice`. That is
        # a claim about rbs's own call sites, not about Ruby — `[1, 2, 3].each_slice(2)` yields `[3]` last
        # — and it leaked into every analysed project: the blockless form typed as a fixed pair (so a
        # `nil` guard on the second slot folded away) and the block form returned `void` instead of the
        # receiver. Unloading the file leaves core's `Enumerator[Array[Elem], self]`, which agrees with the
        # block form's `Array[Elem]`. The other shims (`bundler.rbs`, `rubygems.rbs`) only add missing
        # declarations and stay. Fails soft to the env as built: a relocated or absent shim, or an rbs API
        # shape this code does not recognise, keeps the pre-#1109 behaviour rather than failing the build.
        # Because errors are rescued, the guard spec in `rbs_loader_spec.rb` is what catches a broken unload,
        # so it must stay green on both lines of the RBS compatibility matrix.
        RBS_LIBRARY = "rbs"
        private_constant :RBS_LIBRARY
        UNSOUND_CORE_SHIMS = %w[shims/enumerable.rbs].freeze
        private_constant :UNSOUND_CORE_SHIMS

        def unload_upstream_core_shims(env, rbs_loader)
          return env unless env.respond_to?(:unload)

          shim_names = upstream_core_shim_names(rbs_loader)
          return env if shim_names.empty?

          buffers = loaded_signature_buffers(env)&.select { |buffer| shim_names.include?(buffer.name.to_s) }
          buffers.nil? || buffers.empty? ? env : env.unload(buffers)
        rescue StandardError
          env
        end

        # rbs 4.x lists its sources through `each_rbs_source`; rbs 3.x keys `signatures` by `Buffer`, and its
        # `unload` matches those very objects with `include?`, so the env's own keys are what it must receive.
        def loaded_signature_buffers(env)
          if env.respond_to?(:each_rbs_source)
            env.each_rbs_source.map(&:buffer)
          elsif env.respond_to?(:signatures)
            env.signatures.keys
          end
        end

        def upstream_core_shim_names(rbs_loader)
          names = Set.new
          rbs_loader.each_dir do |source, dir|
            next unless source.respond_to?(:name) && source.name == RBS_LIBRARY

            UNSOUND_CORE_SHIMS.each { |relative| names << Pathname(dir).join(relative).to_s }
          end
          names
        end

        # True when `content` parses as an RBS signature. {#virtual_rbs_collision_quarantined} uses this to
        # tell a collision-dropped virtual entry (parses, but absent from the env) from a parse-failed one
        # (the synthesizer's own WD6 skip, reported separately).
        def parseable_rbs?(content)
          # Pre-parser encoding guard ({.invalid_encoding?}): invalid UTF-8 raises `ArgumentError` (not
          # `ParsingError`) out of `RBS::Parser.magic_comment`'s regex on rbs 4.1, escaping the rescue below,
          # and could hang the C lexer outright on the older releases the gemspec supports.
          return false if invalid_encoding?(content)

          ::RBS::Parser.parse_signature(::RBS::Buffer.new(name: "(rigor: virtual parse check)", content: content))
          true
        rescue ::RBS::BaseError
          false
        end

        # Backstop for a `RBS::DuplicatedDeclarationError` that only materialises at `resolve_type_names`
        # (which rebuilds the env from `sources`). {.add_virtual_rbs} / {.add_project_parsed_decls}
        # transactionally handle the add-time case — empirically everything on rbs 4.x — but the rbs
        # gemspec range spans `>= 3.0, < 5.0` (ADR-79) and WHERE duplicate detection fires is an
        # rbs-internal choice this code must not depend on. Resolution preference: drop colliding VIRTUAL
        # buffers first (explicit `.rbs` wins), else drop colliding PROJECT `signature_paths:` buffers
        # (issue #777 — bundled RBS wins over a kind-colliding project file), then retry. Every pass
        # removes at least one buffer, so the loop is bounded. A duplicate with neither virtual nor
        # project culprits (bundled-vs-bundled), or an env without `#unload` (rbs 3.x), re-raises into
        # the existing one-warning total-failure path.
        #
        # The dropped set is not returned: consumers recover it from the built env via
        # {#virtual_rbs_collision_quarantined}, which also works on a cache HIT where this build never ran.
        def resolve_quarantining_virtual_collisions(env, virtual_rbs, project_files: [])
          virtual_names = virtual_rbs.to_set { |name, _content| name.to_s }
          project_names = Array(project_files).to_set(&:to_s)
          env = UnresolvableUseClauses.prepare(env, virtual_names, project_names)
          # Bound by virtual + project culprit candidates: each pass removes at least one buffer.
          (virtual_names.size + project_names.size + 1).times do
            return [env, env.resolve_type_names]
          rescue ::RBS::DuplicatedDeclarationError, KeyError => e
            env = UnresolvableUseClauses.recover(env, e, virtual_names: virtual_names, project_names: project_names)
          end
          [env, env.resolve_type_names]
        end

        # Prefer dropping colliding VIRTUAL buffers (explicit `.rbs` wins), else PROJECT `signature_paths:`
        # buffers (issue #777 — bundled RBS wins over a kind-colliding project file). A duplicate with
        # neither virtual nor project culprits (bundled-vs-bundled), or an env without `#unload`, re-raises.
        def unload_duplicated_declaration_culprits(env, error, virtual_names:, project_names:)
          raise unless env.respond_to?(:unload)

          culprits = duplicated_declaration_buffer_names(error)
          virtual_culprits = culprits.select { |name| virtual_names.include?(name.to_s) }
          return env.unload(virtual_culprits) unless virtual_culprits.empty?

          # Prefer dropping the project buffer(s): the bundled declaration stays, Greeter/core stay
          # usable, and only the conflicting file is absent.
          project_culprits = select_project_collision_culprits(culprits, project_names)
          raise if project_culprits.empty?

          env.unload(project_culprits)
        end

        def duplicated_declaration_buffer_names(error)
          error.decls.filter_map { |decl| decl.location&.buffer&.name }.uniq
        end

        def select_project_collision_culprits(culprits, project_names)
          culprits.select do |name|
            project_names.include?(File.expand_path(name.to_s))
          rescue ArgumentError, TypeError
            project_names.include?(name.to_s)
          end
        end

        # ADR-5 robustness, second tier. A project `signature_paths:` RBS that *references* a type no loaded
        # signature declares — `def x: () -> DRb::DRbServer` when the `drb` RBS is not available, or a stale
        # reference to its own removed `Textbringer::EditorError` — makes
        # `RBS::DefinitionBuilder#build_instance` raise `NoTypeFoundError`, and (per RBS's all-or-nothing
        # per-class build) that single unresolved reference takes down EVERY method on the class, not just
        # the one signature. Observed on shugo/textbringer: one `DRb::DRbServer` reference left the whole
        # `Textbringer::Commands` module — including its 186-call-site `define_command` DSL — resolving as
        # `Dynamic[Top]`.
        #
        # We synthesize an empty stub for each such referenced-but- undeclared type so the rest of the class
        # builds. A leaf type is stubbed as `class`, its enclosing namespaces as `module`. Stubbed types
        # carry no methods, so a call against a value of a stubbed type would otherwise mis-fire
        # `call.undefined-method`; {MethodDispatcher} consults {#synthesized_type_names} and resolves such
        # calls to `Dynamic[Top]` instead (the same no-false-positive contract as the dependency-source
        # tier).
        #
        # Detection reads the PROJECT declarations and mirrors rbs's own membership test
        # ({.unresolved_referenced_types}); it is bounded to `signature_paths` classes (stdlib / vendored RBS
        # is well-formed) and to {MAX_STUB_PASSES} iterations — a fresh stub can expose a deeper reference the
        # first pass could not see past, but empty stubs reference nothing, so the fixpoint converges quickly.
        MAX_STUB_PASSES = 5

        def stub_missing_referenced_types(base_env, resolved, project_files)
          return resolved if project_files.empty?

          previous = nil
          MAX_STUB_PASSES.times do
            missing = unresolved_referenced_types(resolved, project_files)
            break if missing.empty?

            # Bound the fixpoint by PROGRESS, not by the cap alone. A pass that appends no declaration, or
            # that re-detects the set it already saw, cannot converge — and before this guard the cap was the
            # only stop, so the pathological input paid the full detection sweep five times over (measured on
            # herb: five passes, nothing synthesized). The cap stays as the backstop for a genuinely deepening
            # chain of references.
            current = missing.to_set
            break if current == previous || !append_stub_declarations(base_env, missing)

            previous = current
            resolved = base_env.resolve_type_names
          end
          resolved
        end

        # Robustness (ADR-5): a project whose RBS declares qualified names (`class Foo::Bar`) without ever
        # declaring the enclosing namespace (`module Foo`) is invalid by upstream RBS rules —
        # `RBS::DefinitionBuilder#build_instance` raises `NoTypeFoundError: Could not find ::Foo`, which the
        # loader's fail-soft rescue turns into a silent dispatch miss (every method on every such class
        # degrades to `Dynamic[Top]`). This is a common authoring mistake (e.g. shugo/textbringer ships a
        # `sig/` that `rbs validate` itself rejects). Rather than let an otherwise-usable signature set
        # contribute nothing, synthesize an empty `module` declaration for each undeclared enclosing
        # namespace so the definitions build. We only ever add names that are absent — a genuinely-declared
        # namespace (module or class, here or in a loaded gem) is left untouched.
        def synthesize_missing_namespaces(env)
          missing = collect_missing_namespaces(env)
          return if missing.empty?

          source = missing.map { |name| "module #{name}\nend\n" }.join
          buffer = ::RBS::Buffer.new(name: SYNTHETIC_NAMESPACE_BUFFER, content: source)
          _, directives, decls = ::RBS::Parser.parse_signature(buffer)
          add_parsed_decls(env, buffer, directives, decls)
        rescue ::RBS::BaseError
          # Fail-soft: synthesis is an opportunistic uplift, never a hard requirement. A parse failure here
          # just leaves the env as it was (dispatch misses on the affected classes).
          nil
        end

        # Returns the `::`-stripped names of every enclosing namespace that some declaration references but
        # no declaration defines, shallowest-first so the synthesized source declares `Foo` before
        # `Foo::Bar`.
        def collect_missing_namespaces(env)
          declared = env.class_decls.keys.to_set
          missing = {}
          env.class_decls.each_key do |type_name|
            path = type_name.namespace.path
            path.each_index do |i|
              prefix = path[0..i]
              full = ::RBS::TypeName.parse("::#{prefix.join('::')}")
              missing[prefix.join("::")] = prefix.length unless declared.include?(full)
            end
          end
          missing.sort_by { |_name, depth| depth }.map(&:first)
        end

        # The absolute paths of every `.rbs` file under the project's `signature_paths:` (NOT vendored /
        # stdlib RBS — those are well-formed, so attempting to build them would only waste time). Used to
        # scope the referenced-type build sweep.
        #
        # @param library_paths — issues #3030 / #3044 — the entries of `signature_paths` read as rbs reads a library,
        #   without the files below a `_`-prefixed directory ({RbsCollectionDiscovery.hidden_file?}). Compared by
        #   spelling, as the loader receives both lists from one `Environment.for_project` call.
        def project_sig_files(signature_paths, library_paths = [])
          library = library_paths.to_set(&:to_s)
          signature_paths.flat_map do |path|
            path = Pathname(path) unless path.is_a?(Pathname)
            next [] unless path.directory?

            files = RootedGlob.glob(path, "**/*.rbs")
            if library.include?(path.to_s)
              files = files.reject { |file| RbsCollectionDiscovery.hidden_file?(path, file) }
            end
            # Issue #3472 — under `rigor mcp` a signature file that is not a regular file (a FIFO named
            # `*.rbs` inside a `signature_paths:` directory) would block the server when a reader reaches
            # it, so the enumeration refuses it with the configuration read's regular-file rule and
            # message shape instead. After the hidden-file filter: a file that would never load cannot
            # block a read. Outside the restriction the file is read as before.
            refuse_non_regular_signature_files(files.to_a)
            files.map { |p| File.expand_path(p) }
          end.to_set
        end

        # Load the project's `signature_paths:` RBS files into `env` ONE FILE AT A TIME, quarantining any file
        # that fails to parse rather than letting it collapse the whole env (the `from_loader` batch parse is
        # all-or-nothing — see {.build_env_for}). A quarantined file's declarations are simply absent, so calls
        # into the types it would have declared read `Dynamic[top]`; the rest of the project's (and all
        # bundled) RBS still loads. The user is told which files were skipped via
        # {RbsLoader#warn_about_quarantined_signatures}, so this is a graceful degrade, not a silent one.
        #
        # Buffer names are the file's absolute path (matching {.project_sig_files}) so {.project_entry?} — which
        # attributes a `class_decls` entry to the project by buffer name — still recognises these declarations.
        # Sorted for a deterministic add order (the env feeds the cache, ADR-54).
        #
        # @param standdowns — issue #1075 — `{signature_path => Set[[class, method, kind]]}`, the members an
        #   inline declaration displaced because it was the more precise side of a consistent pair
        #   ({MemberConsistency::Resolution#signature_standdowns}). They are removed before the file is added.
        # @param subordinate_paths — issue #2978 — the subset loaded after the rest, planned against them as a deferred
        #   file is ({.add_deferred_signatures}) with every one of them as `own`: a member any of them declares stands
        #   down from the subordinate file instead of failing the class's definition build. A gem's `rbs collection`
        #   copy sits behind the gem's own `sig/` this way, so `Bar#a` in both binds the gem's, and `Bar#b` in the
        #   copy alone still loads.
        def add_project_signatures(env, signature_paths, deferred_paths = [], standdowns: {}, subordinate_paths: [],
                                   library_paths: [])
          subordinate = project_sig_files(subordinate_paths, library_paths) - project_sig_files(deferred_paths)
          eager = project_sig_files(signature_paths, library_paths) - project_sig_files(deferred_paths) - subordinate
          eager.sort.each do |file|
            parsed = parse_signature_file(file)
            next if parsed.nil? # quarantined (unparseable) or unreadable — skip so the env survives

            buffer, directives, decls = parsed
            strip_members!(decls, standdowns[file], MemberConsistency::Imports.of(directives)) if standdowns.key?(file)
            add_project_parsed_decls(env, buffer, directives, decls)
          end
          add_deferred_signatures(env, subordinate, eager, standdowns: standdowns)
        end

        # Issue #777 — add one project signature transactionally. `RBS::Environment#add_source` appends to
        # `sources` BEFORE inserting decls, so a mid-insert `RBS::DuplicatedDeclarationError` (class-vs-module
        # kind collision against bundled RBS, or a constant redeclared from core) would otherwise leave a
        # poisoned source that `resolve_type_names` re-raises outside every per-file rescue, collapsing the
        # WHOLE env to nil. Mirror {.add_virtual_rbs}: drop the poisoned source and continue so Greeter /
        # core / every non-conflicting project file still load. Without a `sources` table (rbs 3.x) re-raise
        # into the existing total-failure path — we cannot make the skip transactional there.
        def add_project_parsed_decls(env, buffer, directives, decls)
          add_parsed_decls(env, buffer, directives, decls)
        rescue ::RBS::DuplicatedDeclarationError
          raise unless env.respond_to?(:sources)

          env.sources.reject! { |source| source.buffer.name == buffer.name }
        end

        # Issue #610 — the DEFERRED half: signature files a bundled plugin contributes through its manifest,
        # added after every other source so each can be asked a question the eager half cannot be asked —
        # "does something already declare this class, at a different generic arity?".
        #
        # `plugins/rigor-activerecord/sig` declares `class Relation[Elem]`; `rbs collection install` ships a
        # NON-generic `ActiveRecord::Relation`. Two declarations of one class with different arity make
        # `RBS::DefinitionBuilder` raise `GenericParameterMismatchError`, and Rigor keeps the class KNOWN
        # after a failed build, so every call INTO a relation reads `Dynamic[top]` — the plugin and
        # `rigor-project-init`'s own advice to install the collection cancel each other out.
        #
        # The plugin stands down, not the user's source, for the reason `Reflection.constant_type_at`
        # already encodes: the project's own sources are authoritative for the project. Standing down is
        # strictly better than the collision it replaces — the collection's own declaration builds, where
        # today NEITHER does — and it cannot regress a project without a colliding declaration, because
        # nothing triggers.
        #
        # Granularity is the FILE, not the declaration: a bundled plugin's `sig/` file is single-purpose
        # (rigor-activerecord's is `relation.rbs`, declaring exactly `Relation`), so dropping the file drops
        # exactly the conflicting declaration. Splitting a plugin file that mixes a colliding class with
        # innocent ones is the change to make if that ever stops being true.
        #
        # Issue #2422 — at equal arity the plugin reopens the class, and a method both sources declare fails the
        # definition build (`DuplicatedMethodDefinitionError`) for the class and everything under it; a constant
        # both declare raises `DuplicatedDeclarationError` and drops the plugin's whole file. So the file is planned
        # against the env before it is added ({DeferredSignaturePlan}): a colliding method composes with another
        # source's `def` as an overload continuation, or stands down when the other source is the project's own
        # (`own`, buffer names) or cannot be continued; a colliding declaration stands down on its own; the rest
        # of the file loads. {.deferred_member_standdowns} reads what stood down back off the built env.
        #
        # @param standdowns — issue #2978 — {.add_project_signatures}' members to remove before a file is planned.
        def add_deferred_signatures(env, deferred_files, own = Set.new, standdowns: {})
          deferred_files.sort.each do |file|
            parsed = parse_signature_file(file)
            next if parsed.nil?

            buffer, directives, decls = parsed
            strip_members!(decls, standdowns[file], MemberConsistency::Imports.of(directives)) if standdowns.key?(file)
            next if generic_arity_conflict(env, decls)

            add_project_parsed_decls(env, buffer, directives, DeferredSignaturePlan.plan(decls, env, own))
          end
        end

        # Issue #610 — which deferred (plugin-contributed) files stood down, as
        # `[absolute_path, class_name, existing_arity, incoming_arity, existing_file]`, sorted. DERIVED from a built env
        # rather than recorded during the build, for {RbsLoader#quarantined_signatures}' reason: a cache HIT
        # never runs the build, and a condition only the build knew would silently disappear on the second
        # run. Re-asking the same question of the FINAL env gives the same answer — the file's declaration is
        # absent from it, and the source that displaced it is still there with its own arity.
        def deferred_standdowns(env, deferred_paths)
          return [] if env.nil? || deferred_paths.nil? || deferred_paths.empty?

          project_sig_files(deferred_paths).sort.filter_map do |file|
            parsed = parse_signature_file(file)
            next if parsed.nil?

            conflict = generic_arity_conflict(env, parsed[2])
            conflict && [file, *conflict]
          end
        end

        # Issue #2422 — the members {.add_deferred_signatures} left out of each deferred file it loaded, as
        # `[absolute_path, declaration, nil, nil, cause_file, :member]` — `declaration` reading `Object#acts_like?`
        # or `Time.at`, `cause_file` the buffer of the source that declares it, or nil when that cannot be named.
        # Derived from the built env for {.deferred_standdowns}' reason; a file that stood down whole is
        # {.deferred_standdowns}' row, and one the env does not hold has nothing to read back.
        def deferred_member_standdowns(env, deferred_paths)
          return [] if env.nil? || deferred_paths.nil? || deferred_paths.empty?

          loaded = loaded_signature_buffers(env)&.to_set { |buffer| buffer.name.to_s } || Set.new
          project_sig_files(deferred_paths).sort.flat_map do |file|
            parsed = loaded.include?(file) ? parse_signature_file(file) : nil
            next [] if parsed.nil? || generic_arity_conflict(env, parsed[2])

            rows = DeferredSignaturePlan.standdown_rows(env, file, parsed[2]).sort_by(&:first)
            rows.map { |label, cause| [file, label, nil, nil, cause, :member] }
          end
        end

        # The first `[class_name, existing_arity, incoming_arity, existing_file]` where `decls` would
        # re-declare a class the env already has with a DIFFERENT number of type parameters, or nil when
        # they agree everywhere. Equal arity is not a conflict: RBS reopens the class, which is the ordinary
        # and supported case, so the stand-down must not fire on it.
        #
        # The existing arity is read off the entry's FIRST declaration, never through `entry.type_params`:
        # rbs 4.x's `ClassEntry#type_params` validates every declaration against the first before answering
        # and raises `GenericParameterMismatchError` on an entry that already disagrees with itself (rbs
        # 3.x's does not), so the derived reader ({.deferred_standdowns}) raised on exactly the env it exists
        # to describe — one a user's own two sources collided, or one the cache served from before the
        # producer passed the deferred list. The first declaration is also the one rbs compares against.
        # `existing_file` is that declaration's buffer name — the source that displaced the plugin's — or
        # nil when it has none or carries only the cached-position sentinel.
        def generic_arity_conflict(env, decls)
          each_declared_class(decls) do |name, arity|
            entry = env.class_decls[::RBS::TypeName.parse(name)]
            next if entry.nil?

            first = entry_declarations(entry).first
            existing = first.respond_to?(:type_params) ? first.type_params&.size : nil
            return [name, existing, arity, declaration_buffer_name(first)] if existing && existing != arity
          end
          nil
        end

        def declaration_buffer_name(decl)
          location = decl.respond_to?(:location) ? decl.location : nil
          buffer = location&.buffer
          name = buffer.nil? ? nil : buffer.name.to_s
          return nil if name.nil? || name.empty? || name == CACHED_LOCATION_BUFFER_NAME

          name
        end

        # Yields `[absolute_class_name, type_param_count]` for every class declared anywhere in `decls`,
        # descending through modules and nested classes. Names inside a `module`/`class` body are parsed
        # RELATIVE, so the enclosing path is accumulated here — the env is keyed by absolute name, and
        # comparing a relative `Relation` against it would silently never match.
        def each_declared_class(decls, prefix = [], &block)
          decls.each do |decl|
            case decl
            when ::RBS::AST::Declarations::Module
              each_declared_class(decl.members, declared_class_path(decl, prefix), &block)
            when ::RBS::AST::Declarations::Class
              inner = declared_class_path(decl, prefix)
              block.call("::#{inner.join('::')}", decl.type_params.size)
              each_declared_class(decl.members, inner, &block)
            end
          end
        end

        # The quarantine note for a file rejected by {.invalid_encoding?} — worded to be distinct from any
        # rbs-emitted parse error so specs (and users) can tell Rigor's pre-parser skip from the parser's own
        # UTF-8 diagnostics.
        INVALID_ENCODING_NOTE = "not valid UTF-8 — skipped before reaching the RBS parser"

        # Pre-parser guard for content Rigor hands to `RBS::Parser`. On rbs 4.1+ an invalid UTF-8 byte is a
        # clean `ParsingError` (ruby/rbs#2983), but on the older releases the gemspec supports (`>= 3.0,
        # < 5.0`) the C lexer could infinite-loop or abort on it (fixed upstream in ruby/rbs#2973) — a hang no
        # `rescue` can catch, and the one failure mode the quarantine's fail-soft rescues cannot absorb. So
        # the check runs before the parser on every rbs version: uniform behaviour, and the quarantine note
        # stays actionable ("fix the file's encoding") rather than version-dependent.
        def invalid_encoding?(content)
          !content.valid_encoding?
        end

        # Parse one project `.rbs` into `[buffer, directives, decls]`, or nil when it is unparseable /
        # unreadable / not valid UTF-8. Mirrors `RBS::EnvironmentLoader#each_signature`'s per-file parse so
        # the decls register identically to the loader's batch path.
        def parse_signature_file(file)
          content = read_signature_file(file)
          return nil if invalid_encoding?(content)

          buffer = ::RBS::Buffer.new(name: file, content: content)
          _buffer, directives, decls = ::RBS::Parser.parse_signature(buffer)
          [buffer, directives, decls]
        rescue ::RBS::ParsingError, *UnreadableSignature::ERRORS
          nil
        end

        # Issue #3472 — the read behind {.parse_signature_file}. Under the MCP restriction the type is
        # checked on the open descriptor (a non-blocking open, as the configuration read does), so a
        # signature file swapped for a FIFO between enumeration and this read is refused here instead of
        # blocking; a directory still fails its read into the quarantine below. Outside the restriction
        # the plain read stands.
        def read_signature_file(file)
          unless defined?(::Rigor::Configuration) && ::Rigor::Configuration.respond_to?(:refuse_non_regular_file!) &&
                 ::Rigor::Configuration::Loader.regular_files_only?
            return File.read(file, encoding: "UTF-8")
          end

          File.open(file, File::RDONLY | File::NONBLOCK, binmode: true) do |io|
            stat = io.stat
            if !stat.file? && !stat.directory?
              raise ConfigurationError,
                    "signature path is not a regular file: #{file} (rigor mcp reads only regular files)"
            end

            io.read.force_encoding("UTF-8")
          end
        end

        # The project `signature_paths:` files that FAIL to parse (or are not valid UTF-8), as
        # `[absolute_path, first_error_line]` pairs (sorted, deterministic). Detection is independent of
        # {.add_project_signatures} so the warning fires even on a cache hit (where the env was already built
        # with the file quarantined). Cheap: it only re-parses the user's own (usually small) `sig/` set, and
        # returns empty immediately when there is no `signature_paths:`.
        def quarantined_project_signatures(signature_paths, library_paths = [])
          project_sig_files(signature_paths, library_paths).sort.filter_map do |file|
            # The note carries the path itself because the warn composer prints only this element — a
            # `ParsingError` message embeds its `path:line:` prefix, so the composer never adds one.
            content = File.read(file, encoding: "UTF-8")
            next [file, "#{file}: #{INVALID_ENCODING_NOTE}"] if invalid_encoding?(content)

            buffer = ::RBS::Buffer.new(name: file, content: content)
            ::RBS::Parser.parse_signature(buffer)
            nil
          rescue ::RBS::ParsingError => e
            [file, e.message.to_s.lines.first.to_s.strip]
          rescue *UnreadableSignature::ERRORS
            nil
          end
        end

        # Issue #777 — project `signature_paths:` files that PARSE but are absent from the built env because
        # {.add_project_parsed_decls} / {.resolve_quarantining_virtual_collisions} quarantined a duplicated
        # declaration (typically class-vs-module or a constant already shipped by bundled RBS). Derived from
        # the env like {#virtual_rbs_collision_quarantined}, so a cache HIT reports the same condition.
        #
        # Path membership alone is not enough: the suite's {RbsEnvMemo} reuses a byte-identical env across
        # `Dir.mktmpdir` roots when `signature_paths:` are relative (`sig/sink.rbs`), leaving buffers named
        # after the FIRST path. A later example's absolute path is then absent from `present` even though
        # the declarations loaded — that used to spam `duplicated declaration against bundled RBS` banners
        # (~60 per CI shard) for fixtures that never collided. Basename + content equality catches that
        # reuse without hiding a real quarantine (e.g. project `class Base64` vs bundled `module Base64`,
        # same basename, different bytes).
        COLLISION_QUARANTINE_NOTE =
          "duplicated declaration against bundled RBS — quarantined so the rest of the RBS env still loads"

        def collision_quarantined_project_signatures(env, signature_paths, library_paths = [])
          return [] if env.nil?

          present = env.buffers.to_set do |buffer|
            name = buffer.name
            next name.to_s unless name

            File.expand_path(name.to_s)
          rescue ArgumentError, TypeError
            name.to_s
          end
          buffers_by_basename = env.buffers.group_by { |buffer| File.basename(buffer.name.to_s) }
          project_sig_files(signature_paths, library_paths).sort.filter_map do |file|
            next if present.include?(file)
            next if parse_signature_file(file).nil? # parse / encoding quarantine owns these
            next if project_signature_loaded_under_other_path?(file, buffers_by_basename)

            [file, "#{file}: #{UnresolvableUseClauses.note(env, file) || COLLISION_QUARANTINE_NOTE}"]
          end
        end

        # True when `file`'s bytes are already in `env` under a different absolute path (same basename).
        # See {#collision_quarantined_project_signatures} — keeps memoised env reuse from looking like a
        # collision quarantine.
        def project_signature_loaded_under_other_path?(file, buffers_by_basename)
          peers = buffers_by_basename[File.basename(file)]
          return false if peers.nil? || peers.empty?

          content = File.read(file, encoding: "UTF-8")
          peers.any? { |buffer| buffer.content == content }
        # Defensive: the caller has already skipped an unreadable file through `parse_signature_file`.
        rescue *UnreadableSignature::ERRORS
          false
        end

        # The `::`-stripped names of every type a PROJECT signature references that no loaded declaration
        # provides — the input to {.append_stub_declarations}.
        #
        # Detection READS the declarations; it does not build them. Until #207 it built every project class
        # instance- and singleton-side with a throwaway `RBS::DefinitionBuilder` and recovered the name from
        # the raised `NoTypeFoundError` — correct by construction, and **7.84M allocations, a third of a cold
        # `check lib`** on Rigor's own tree, to find nothing once `sig/` is self-consistent. The walk below
        # costs ~21k.
        #
        # It mirrors rbs's raise sites, so the answer is the builder's:
        #
        # * `DefinitionBuilder#validate_type_presence` over the ARGS of a super class, a module `self` type,
        #   and a mixin. The name itself is deliberately NOT checked: a missing super class or mixin raises
        #   `NoSuperclassFoundError` / `NoMixinFoundError`, which this pass has never stubbed.
        # * `VarianceCalculator#type` over every method type `validate_type_params` reaches, which raises for
        #   `ClassInstance` / `Interface` / `Alias` only. It skips `initialize`, and it is not called for the
        #   singleton side — so a name reachable only through `def initialize:` or `def self.x:` is not
        #   reported here, exactly as the builder did not report it. Stubbing those names anyway cost
        #   allocations on the corpus and changed no diagnostic.
        #
        # Membership is decided with the builder's own predicate ({.declared_reference?}), so a name reported
        # here is one no declaration in the env provides. A resolvable name can never be reported, which is
        # what keeps the stub safe: ADR-5 tier 2 trades precision for a fail-soft, and a stub for a name that
        # WOULD have resolved would shadow a real type instead.
        #
        # One reduction in scope. The builder also walked each project class's ANCESTORS, so a dangling
        # reference inside a *gem's* signature reachable from a project class was reported too; this walk
        # reads project declarations only. No such name occurs across the eight RBS-shipping projects the
        # change was measured on, and the cost of missing one is the fail-soft `Dynamic` ADR-5 tier 2 already
        # accepts — not a false diagnostic. A project INTERFACE's own dangling reference is likewise not
        # reported, and likewise was not by the builder (`validate_type_params` does not variance-walk the
        # methods a class imports from an interface) — pinned by spec so the two stay together.
        #
        # Equivalence with the builder sweep is pinned by spec, which keeps the sweep as its oracle. Full
        # evaluation: `docs/notes/20260730-stub-pass1-static-detection-evaluation.md`.
        def unresolved_referenced_types(env, project_files)
          missing = {}
          checked = {}
          env.class_decls.each_value do |entry|
            next unless project_entry?(entry, project_files)

            entry_declarations(entry).each { |decl| collect_declaration_references(env, decl, missing, checked) }
          end
          missing.keys
        end

        # Decl-level references the builder validates: a super class's / module self type's / mixin's type
        # ARGUMENTS, plus every member. `super_class` is a `Declarations::Class` accessor and `self_types` a
        # `Declarations::Module` one, so both are reached behind a shape check.
        def collect_declaration_references(env, decl, missing, checked)
          if decl.respond_to?(:super_class)
            decl.super_class&.args&.each { |arg| collect_type_references(env, arg, missing, checked) }
          end
          if decl.respond_to?(:self_types)
            decl.self_types&.each do |self_type|
              self_type_args(self_type).each { |arg| collect_type_references(env, arg, missing, checked) }
            end
          end
          collect_member_references(env, decl.members, missing, checked)
        end

        # The type arguments of a module's self type. A `singleton(X)` one has no `args` reader at all, and its
        # class exists only on newer rbs lines, so it is told apart by shape (#4141).
        def self_type_args(self_type)
          self_type.respond_to?(:args) ? self_type.args : []
        end

        # Member-level references. `initialize` and the singleton side are skipped because
        # `validate_type_params` never reaches them (see {.unresolved_referenced_types}); `:singleton_instance`
        # (`def self?.x`) defines the instance side too, so it is NOT skipped.
        def collect_member_references(env, members, missing, checked)
          members.each do |member|
            next if member.respond_to?(:kind) && member.kind == :singleton

            case member
            when ::RBS::AST::Members::MethodDefinition
              next if member.name == :initialize

              member.overloads.each do |overload|
                collect_type_references(env, overload.method_type, missing, checked)
              end
            when ::RBS::AST::Members::AttrReader, ::RBS::AST::Members::AttrWriter,
                 ::RBS::AST::Members::AttrAccessor
              collect_type_references(env, member.type, missing, checked)
            when ::RBS::AST::Members::Include, ::RBS::AST::Members::Extend,
                 ::RBS::AST::Members::Prepend
              member.args.each { |arg| collect_type_references(env, arg, missing, checked) }
            end
          end
        end

        # Walks one type (or method type) and appends the names no declaration provides. Only the three node
        # classes `VarianceCalculator#type` raises for carry a checkable name; everything else is traversed for
        # the types nested inside it.
        def collect_type_references(env, type, missing, checked)
          return if type.nil?

          case type
          when ::RBS::Types::ClassInstance, ::RBS::Types::Interface, ::RBS::Types::Alias
            name = type.name
            name = name.absolute! unless name.absolute?
            missing[name.to_s.sub(/\A::/, "")] = true unless declared_reference?(env, name, checked)
          end
          return unless type.respond_to?(:each_type)

          type.each_type do |nested|
            collect_type_references(env, nested, missing, checked)
          end
        end

        # Issue #3954 — true on the rbs lines whose `DefinitionBuilder` resolves method types lazily
        # (4.3+): no eager `NoTypeFoundError` for an unresolvable member type, so the post-build check in
        # {#reject_unresolved_definition} must supply what the builder stopped doing. Memoised: the rbs
        # version cannot change mid-run.
        def lazy_builder_line?
          LAZY_BUILDER_LINE
        end

        # Issue #3954 — the first referenced name no declaration in `env` provides, walking `entry`'s
        # declarations in builder order (super/self-type arguments, then members), as
        # `[type_name, location]` (the name as the type spells it), or nil when every reference resolves.
        # The member filter mirrors {.collect_member_references}: `:singleton` members and `initialize`
        # are skipped.
        #
        # Issue #4102 — one walk serves both sides, because it is the one the eager (≤ 4.2) builder ran for
        # both: `build_singleton` raised on the instance side's dangling member type too (the
        # class-level `validate_type_params`), and never on a `def self.x:`'s. A singleton-only dangling
        # name builds on 4.2 and is still tolerated here, so a correct program calling `Factory.make` is not
        # degraded to `Dynamic` by a name only the singleton side mentions. Feeds the post-build check in
        # {#build_instance_definition} / {#build_singleton_definition} on the lazy-builder lines.
        def first_unresolved_reference(env, entry)
          checked = {}
          entry_declarations(entry).each do |decl|
            found = first_unresolved_in_declaration(env, decl, checked)
            return found if found
          end
          nil
        end

        def first_unresolved_in_declaration(env, decl, checked)
          if decl.respond_to?(:super_class)
            decl.super_class&.args&.each do |arg|
              found = first_unresolved_in_type(env, arg, checked)
              return found if found
            end
          end
          if decl.respond_to?(:self_types)
            decl.self_types&.each do |self_type|
              self_type_args(self_type).each do |arg|
                found = first_unresolved_in_type(env, arg, checked)
                return found if found
              end
            end
          end
          first_unresolved_in_members(env, decl.members, checked)
        end

        def first_unresolved_in_members(env, members, checked)
          members.each do |member|
            next if member.respond_to?(:kind) && member.kind == :singleton
            next if member.is_a?(::RBS::AST::Members::MethodDefinition) && member.name == :initialize

            found = first_unresolved_in_member(env, member, checked)
            return found if found
          end
          nil
        end

        def first_unresolved_in_member(env, member, checked)
          case member
          when ::RBS::AST::Members::MethodDefinition
            member.overloads.each do |overload|
              found = first_unresolved_in_type(env, overload.method_type, checked)
              return found if found
            end
            nil
          when ::RBS::AST::Members::AttrReader, ::RBS::AST::Members::AttrWriter,
               ::RBS::AST::Members::AttrAccessor
            first_unresolved_in_type(env, member.type, checked)
          when ::RBS::AST::Members::Include, ::RBS::AST::Members::Extend,
               ::RBS::AST::Members::Prepend
            member.args.each do |arg|
              found = first_unresolved_in_type(env, arg, checked)
              return found if found
            end
            nil
          end
        end

        def first_unresolved_in_type(env, type, checked)
          return if type.nil?

          case type
          when ::RBS::Types::ClassInstance, ::RBS::Types::Interface, ::RBS::Types::Alias
            name = type.name
            # Issue #4102 — the name as written after rbs's own resolution, not re-spelled: the eager
            # builder's raise reported it so (`::Nope::Entry` for an `@rbs use` import, `Nope` for a bare
            # unresolved name), and the diagnostic's text follows the error's.
            return [name, type.location] unless declared_reference?(env, name.absolute? ? name : name.absolute!,
                                                                    checked)
          end
          return unless type.respond_to?(:each_type)

          type.each_type do |nested|
            found = first_unresolved_in_type(env, nested, checked)
            return found if found
          end
          nil
        end

        # `DefinitionBuilder#validate_type_name`'s membership test, memoised per env walk (a project's method
        # signatures name the same handful of types over and over). A name whose normalization raises is
        # treated as declared: repairing it is not this pass's job, and a wrong stub is the worse failure.
        def declared_reference?(env, name, checked)
          key = name.to_s
          return checked[key] if checked.key?(key)

          checked[key] = begin
            env.type_name?(env.normalize_type_name(name))
          rescue StandardError
            true
          end
        end

        # Normalises a `class_decls` entry's representative declaration across the gemspec's supported RBS
        # range (`rbs >= 3.0, < 5.0`). RBS 4.x exposes it as `entry.primary_decl` (the AST declaration
        # directly). RBS 3.x's `entry.primary` validates the type parameters of every declaration first and
        # raises `GenericParameterMismatchError` on a disagreement, which took the whole environment down
        # (#3858), so the same choice is made here without it: the first declaration naming a superclass,
        # else the first. Returns nil for an entry with no declaration.
        def primary_decl_for(entry)
          return entry.primary_decl if entry.respond_to?(:primary_decl)

          decls = entry_declarations(entry)
          decls.find { |decl| decl.respond_to?(:super_class) && decl.super_class } || decls.first
        end

        # Collects the AST declaration nodes behind a `class_decls` entry across the supported RBS range (`rbs
        # >= 3.0, < 5.0`). RBS 4's `ModuleEntry` / `ClassEntry` expose `each_decl` yielding bare AST
        # declarations; RBS 3.x exposes `decls`, an array of `MultiEntry::D` wrappers whose `#decl` is the AST
        # declaration. The single-`decl` shape is handled defensively so the loader survives an rbs-gem minor
        # bump. Class-side because both the env-build detection walk and the instance-side
        # `#names_synthesized_in` need it, and the guard must stay single-rooted.
        def entry_declarations(entry)
          if entry.respond_to?(:each_decl)
            [].tap { |acc| entry.each_decl { |decl| acc << decl } }
          elsif entry.respond_to?(:decls)
            entry.decls.map { |d| d.respond_to?(:decl) ? d.decl : d }
          elsif entry.respond_to?(:decl)
            [entry.decl]
          else
            []
          end
        end

        # Appends freshly-parsed declarations to an `RBS::Environment` across the gemspec's supported RBS
        # range (`rbs >= 3.0, < 5.0`). RBS 4.x wraps the declarations in an `RBS::Source::RBS` and takes them
        # through `env.add_source`; RBS 3.x has neither `RBS::Source` nor `add_source` and instead registers
        # them with `env.add_signature(buffer:, directives:, decls:)` (a bare `env << decl` is NOT enough —
        # it skips the `signatures` table that `resolve_type_names` rebuilds from, so the synthesized
        # declarations silently vanish on resolve). Without this guard the synthesis paths
        # (`synthesize_missing_namespaces`, `append_stub_declarations`, `add_virtual_rbs`) crashed under RBS
        # 3.x with `uninitialized constant RBS::Source`.
        def add_parsed_decls(env, buffer, directives, decls)
          decls ||= []
          directives ||= []
          if env.respond_to?(:add_source)
            env.add_source(::RBS::Source::RBS.new(buffer, directives, decls))
          elsif env.respond_to?(:add_signature)
            env.add_signature(buffer: buffer, directives: directives, decls: decls)
          else
            decls.each { |decl| env << decl }
          end
        end

        # True when a `class_decls` entry was declared in one of the project's own signature files (by
        # declaration location), so the sweep skips the bundled stdlib / vendored universe.
        def project_entry?(entry, project_files)
          decl = primary_decl_for(entry)
          location = decl&.location
          buffer_name = location&.buffer&.name
          return false unless buffer_name

          project_files.include?(File.absolute_path(buffer_name.to_s))
        end

        # Adds empty stub declarations for the missing referenced types (and any enclosing namespace they
        # need) to the pre-resolve env, tagged with {SYNTHETIC_STUB_BUFFER}. Returns true when at least one
        # declaration landed, so {.stub_missing_referenced_types} can stop on a pass that made no progress.
        #
        # Each name gets the declaration kind its own syntax requires ({.stub_declaration_for}), and each
        # declaration is validated ALONE before it joins the buffer. Declaring every name `class` — the shape
        # before #237 — made a dangling interface (`_Foo`) or type-alias (`foo`) reference unparseable, and
        # since the batch shares one buffer the `RBS::BaseError` rescue below then discarded every stub in it,
        # well-formed ones included. Measured on herb, whose 74 missing names are all dangling type aliases:
        # the pass synthesized nothing at all, leaving the project's 48 signature files inert, while still
        # paying for the detection sweep. A per-declaration check costs one small parse per name and bounds
        # the damage of one bad name to itself.
        #
        # Names already declared in `base_env` are skipped — exactly the `declared.include?` guard
        # {.collect_missing_namespaces} applies. Without it, stubbing a nested reference (`Foo::Bar::Baz`)
        # re-emits its enclosing prefix (`Foo::Bar`) as a `module`, and when that prefix is already a `class`
        # in the project's own `sig/` the kind mismatch makes `resolve_type_names` raise
        # `RBS::DuplicatedDeclarationError`, collapsing the WHOLE env to nil (every type-of query then
        # degrades to `Dynamic[Top]`). One malformed `.rbs` must not disproportionately blind the analysis: a
        # subclass sig that references an inherited nested type (`class GitAdapter; def x: () ->
        # GitAdapter::Revision`) was the real-world trigger — see the 2026-07-04 redmine onboarding note.
        def append_stub_declarations(base_env, missing)
          declared = declared_type_names(base_env)
          names = missing.to_set
          missing.each do |name|
            parts = name.split("::")
            (1...parts.length).each { |i| names << parts[0, i].join("::") }
          end
          names = names.reject { |name| declared.include?(name) }.to_set
          return false if names.empty?

          source = names.sort_by { |n| n.count(":") }.filter_map do |name|
            declaration = stub_declaration_for(name, names)
            declaration if parseable_rbs?(declaration)
          end.join
          return false if source.empty?

          buffer = ::RBS::Buffer.new(name: SYNTHETIC_STUB_BUFFER, content: source)
          _, directives, decls = ::RBS::Parser.parse_signature(buffer)
          add_parsed_decls(base_env, buffer, directives, decls)
          true
        rescue ::RBS::BaseError
          false
        end

        # The declaration one stubbed name needs, keyed on the syntax of its leaf:
        #
        # * a name other stubbed names nest inside is a namespace, so `module`;
        # * an RBS interface name (`_Foo`) may only be declared `interface`;
        # * a type-alias name (`foo`) may only be declared `type`, and aliases `untyped` so a value of that
        #   type reads as `Dynamic[Top]` — the honest answer for a type Rigor invented;
        # * anything else is `class` (referenced types appear in instance position far more often than as
        #   mixins).
        #
        # The interface stub is FP-safe without joining {#synthesized_type_names}: {RbsTypeTranslator} maps
        # every interface type to untyped, and the nil / non-nil acceptance guards in {Analysis::CheckRules}
        # treat a method-less interface as accepting everything.
        def stub_declaration_for(name, names)
          leaf = name.split("::").last.to_s
          if names.any? { |other| other != name && other.start_with?("#{name}::") }
            "module #{name}\nend\n"
          elsif leaf.start_with?("_")
            "interface #{name}\nend\n"
          elsif leaf.match?(/\A[a-z]/)
            "type #{name} = untyped\n"
          else
            "class #{name}\nend\n"
          end
        end

        # The `::`-stripped names of every class / module / class-alias declaration already present in
        # `env`, so the synthesis paths never re-declare (and thereby duplicate) a real declaration.
        def declared_type_names(env)
          names = env.class_decls.keys.map { |n| n.to_s.sub(/\A::/, "") }
          if env.respond_to?(:class_alias_decls)
            names.concat(env.class_alias_decls.keys.map { |n| n.to_s.sub(/\A::/, "") })
          end
          names.to_set
        end

        # ADR-32 WD4 — merge synthesised-from-source RBS strings into the freshly-built environment. Each
        # entry is a `[virtual_filename, rbs_source]` pair. `virtual_filename` is purely for diagnostic
        # provenance (RBS parse errors cite it) — it is not a real file path. Per WD6 the synthesizer-emit
        # path is responsible for catching its own parse errors and returning `nil` rather than garbage; this
        # method assumes its input is parseable and only rescues `RBS::ParsingError` as a fail-soft.
        # @param inline_standdowns — issue #1075 — the `[class, method, kind]` keys whose inline member
        #   stands down because a project `.rbs` declares the same member and ADR-112 WD5's consistency rule
        #   let the `.rbs` bind ({MemberConsistency::Resolution#inline_standdowns}). Removing them before the
        #   declaration is added keeps the two from colliding and costing the whole class its method surface.
        #   The outcome is reported, never silent: {RbsLoader#member_consistency} re-derives the same records
        #   for the run's rows.
        def add_virtual_rbs(env, virtual_rbs, inline_standdowns: Set.new)
          return if virtual_rbs.nil? || virtual_rbs.empty?

          virtual_rbs.each do |filename, content|
            next if content.nil? || content.empty?
            # Same pre-parser guard as {.parse_signature_file}: a synthesizer echoing project bytes can carry
            # invalid UTF-8, which pre-4.1 rbs lexers could hang on — and a hang escapes the rescue below.
            next if invalid_encoding?(content.to_s)

            buffer = ::RBS::Buffer.new(name: filename.to_s, content: content.to_s)
            _, directives, decls = ::RBS::Parser.parse_signature(buffer)
            unless inline_standdowns.empty?
              strip_members!(decls, inline_standdowns, MemberConsistency::Imports.of(directives))
            end
            add_parsed_decls(env, buffer, directives, decls)
          rescue ::RBS::BaseError
            # WD6 fail-soft: a single broken virtual RBS contribution does not pull the whole env down — for
            # a parse error, skipping the entry is enough. But `RBS::Environment#add_source` appends to
            # `env.sources` BEFORE inserting decls, so when the raise is a mid-insert
            # `RBS::DuplicatedDeclarationError` (the entry declares a constant the project's own `sig/`
            # already declares — the expected state for a project migrating between `sig/` and inline
            # annotations, not an authoring error), the POISONED SOURCE is left behind, and
            # `resolve_type_names` — which rebuilds the env from `sources` — re-raises the same error outside
            # this rescue and collapses the WHOLE env to nil (measured on herb: 1,490 classes → 0, `require`
            # itself stopped resolving, 74 false `call.unresolved-toplevel`). Make the skip transactional:
            # drop the poisoned source. The explicit `.rbs` declaration wins — the spec keeps standalone
            # `.rbs` files "the preferred place for complete type definitions" (`overview.md`) — and
            # {#warn_about_virtual_rbs_collisions} names the dropped file. `sources` is the rbs 4.x shape;
            # under the 3.x API this degrades to today's behaviour.
            env.sources.reject! { |source| source.buffer.name == buffer.name } if env.respond_to?(:sources)
          end
        end

        # Issue #1075 / ADR-112 WD5 — the member-level half of inline-vs-`sig/` consistency, which replaced
        # #824's "`sig/` wins per member" (ADR-32 WD13).
        #
        # A method declared BOTH by a project `.rbs` and by an inline annotation in its own `.rb` lands twice
        # in one `RBS::Environment`: rbs merges the two sources into a single `ClassEntry` and ranks neither,
        # so `RBS::DefinitionBuilder::MethodBuilder::Methods#validate!` raises
        # `RBS::DuplicatedMethodDefinitionError` and the WHOLE class loses its method surface — every call on
        # it, real methods and typos alike, reads `Dynamic[top]`. Measured on Rigor's own tree while
        # [#779](https://github.com/rigortype/rigor/pull/779) was evaluated: 17 of 234 annotated files
        # overlapped `sig/`, and the collision took 44 classes down. Steep 2.1 / rbs 4.1 have no precedence
        # rule to follow here (ADR-32 WD13), so exactly one of the two members has to go before the
        # environment is built. {MemberConsistency} decides which: the more precise of two consistent
        # declarations binds, and on a contradiction or an undecidable pair the `.rbs` does.
        #
        # @return a {MemberConsistency::Resolution}. {MemberConsistency::EMPTY} — and free — for a project
        #   that contributes no inline RBS, which is every project without a `source_rbs_synthesizer:` plugin.
        #
        # Derived from the loader's INPUTS — the synthesized sources and the project's signature files —
        # never from a built environment, for {RbsLoader#quarantined_signatures}' reason turned inside out: a
        # cache HIT never runs the build, and a stripped member leaves no trace in the environment to read
        # back. The build and {RbsLoader#member_consistency} call this same function on the same two inputs,
        # so the members they strip and the rows they report agree warm and cold.
        def member_consistency_for(project_files, virtual_rbs, proof: nil)
          return MemberConsistency::EMPTY if virtual_rbs.nil? || virtual_rbs.empty?

          signature_members, shadowable = signature_member_index(project_files, virtual_rbs)
          inline_members = inline_member_entries(virtual_rbs, all: !signature_members.empty?)
          MemberConsistency.resolve(signature_members, inline_members, shadowable: shadowable, proof: proof)
        end

        # `[owners, shadowable]`. `owners` is `{[class_name, method_name, kind] => [signature_path, member,
        # visibility, imports]}` for every method-shaped or instance-variable member the project's own
        # `signature_paths:` files declare and the inline sources also name; the first file in sorted order
        # owns a key two `.rbs` files declare (that pair fails the definition build anyway). `shadowable` is
        # every `::` segment of every class / module name the inline sources and the signature files declare
        # — the names a relative reference might resolve to inside an enclosing namespace
        # ({MemberConsistency::Comparator#faithful?}).
        #
        # The parse is scoped by a substring pre-filter over each file's text: a declaration has to spell its
        # own name, so a signature file mentioning none of the names the inline sources declare cannot
        # collide with them. The filter over-approximates (it matches a name in a comment or a type position
        # too), so it can only cost an unnecessary parse, never miss a collision.
        def signature_member_index(project_files, virtual_rbs)
          names = inline_declared_name_segments(virtual_rbs)
          return [{}, names] if project_files.nil? || project_files.empty? || names.empty?

          shadowable = names.dup
          owners = project_files.to_a.sort.each_with_object({}) do |file, index|
            content = read_signature_text(file)
            next if content.nil?

            merge_declared_segments(content, shadowable)
            next if names.none? { |name| content.include?(name) }

            index_signature_members(index, file, MemberConsistency.parse_source(file, content))
          end
          [owners, shadowable]
        end

        def index_signature_members(index, file, parsed)
          return if parsed.nil?

          each_declared_member(parsed[0]) do |class_name, member, visibility, nesting|
            # Issue #3863 — a mixin keys by the name its file's imports resolve it to, as the inline side
            # does; an uncertain (wildcard) name keys as written, so it pairs only with the same spelling.
            keyed_member = MemberConsistency::Imports.member(parsed[1], member) || member
            member_keys(keyed_member, nesting).each do |method_name, kind|
              index[[class_name, method_name, kind]] ||= [file, member, visibility, parsed[1], nesting].freeze
            end
          end
        end

        # The directive heads a refinement {MemberConsistency::Comparator#refinement_conflicts} checks, used to skip
        # parsing an inline source that carries none when no `.rbs` overlaps it. Narrower than `rigor:v1:` on
        # purpose: rbs-inline's output marks every skeleton `%a{rigor:v1:inferred-return}`, so that prefix is
        # in nearly every synthesized source.
        REFINEMENT_DIRECTIVE_MARKS = ["rigor:v1:return:", "rigor:v1:param:"].freeze
        private_constant :REFINEMENT_DIRECTIVE_MARKS

        # `[[virtual_name, class_name, member, visibility, nesting, imports], ...]` for the inline members
        # {MemberConsistency.resolve} reads: every member when a `.rbs` file may overlap them (`all:`), otherwise
        # only the members of a source that carries a `rigor:v1:return:` / `rigor:v1:param:` refinement, which
        # is checked against its own declared type. Entries {.add_virtual_rbs} would skip are skipped here too.
        def inline_member_entries(virtual_rbs, all:)
          virtual_rbs.each_with_object([]) do |(name, content), entries|
            content = content.to_s
            next if content.empty? || invalid_encoding?(content)
            next unless all || REFINEMENT_DIRECTIVE_MARKS.any? { |mark| content.include?(mark) }

            decls, imports = MemberConsistency.parse_source(name, content)
            next if decls.nil?

            each_declared_member(decls) do |class_name, member, visibility, nesting|
              entries << [name.to_s, class_name, member, visibility, nesting, imports]
            end
          end
        end

        # Removes, in place, every member contributing a key in `keys` (a Set of `[class, method, kind]`,
        # instance-variable keys included, #2440). Nested declarations are descended into after the
        # rejection, and a declaration member contributes no key, so nesting is never itself removed.
        # Members key as their file's `use` imports read them, like {MemberConsistency} keys them
        # (#3863); a mixin a wildcard leaves uncertain keys as written and also strips under a recorded
        # key whose module it may read as.
        def strip_members!(decls, keys, imports = nil, prefix = [], written = [])
          Array(decls).each do |decl|
            next unless declaration_with_members?(decl)
            # Issue #4102 — rbs 4.3's parser hands a declaration with no members a FROZEN empty array, which
            # `reject!` raises on even when it would remove nothing; the raise took the whole environment build
            # down to the plugin-less fallback for any project whose `sig/` met an inline-RBS file.
            next if decl.members.empty?

            inner = declared_class_path(decl, prefix)
            nesting = written + [decl.name.to_s]
            class_name = inner.join("::")
            decl.members.reject! do |member|
              resolved = MemberConsistency::Imports.member(imports, member)
              member_keys(resolved || member, nesting.join("/")).any? do |method_name, kind|
                keys.include?([class_name, method_name, kind]) ||
                  (resolved.nil? && mixin_reading_standdown?(keys, class_name, kind, member, imports, nesting)) ||
                  arg_mismatched_standdown?(keys, class_name, kind, resolved || member, nesting)
              end
            end
            strip_members!(decl.members, keys, imports, inner, nesting)
          end
        end

        # Whether a wildcard-uncertain mixin stands down under a recorded key whose module is one the
        # name as written may read as under this file's imports (#3863 review, the asymmetric case of
        # {MemberConsistency#asymmetric_mixin_pairs}): a recorded `::Ledger::Entry` strips an uncertain
        # `Entry` under `use Ledger::*`, but never an uncertain `Foo::Entry` or one under another
        # namespace, however the last segments coincide.
        # Issue #3944 — the argument-mismatched twin of {mixin_reading_standdown?}: a recorded
        # `Box[String]` key strips the certain inline `Box[Integer]` of the same module, which the
        # exact key never matches and the build would count twice.
        def arg_mismatched_standdown?(keys, class_name, kind, member, nesting)
          return false unless MemberConsistency.mixin_kind(member)

          keys.any? do |(key_class, key_method_name, key_kind)|
            key_class == class_name && key_kind == kind &&
              MemberConsistency.mixin_standdown_key?(key_method_name, member, nesting.join("/"))
          end
        end

        def mixin_reading_standdown?(keys, class_name, kind, member, imports, nesting)
          return false unless MemberConsistency.mixin_kind(member)
          return false if imports.nil?

          readings = imports.possible_names(member.name.to_s, nesting)
          keys.any? do |(key_class, key_method_name, key_kind)|
            key_class == class_name && key_kind == kind &&
              readings.include?(MemberConsistency.mixin_module_name(key_method_name))
          end
        end

        # The class path a declaration contributes to member keys: its name `::`-stripped, under the enclosing
        # path unless the name is absolute. A leading `::` resets the path, as RBS resolves `module A; class
        # ::Abs` to the top-level `Abs` (issue #2474), and so do the children of that declaration. The
        # `nesting` a mixin is keyed by is not reset: it keeps the names as written, which is the lexical
        # scope a relative mixin name resolves through.
        def declared_class_path(decl, prefix)
          base = decl.name.to_s.start_with?("::") ? [] : prefix
          base + [decl.name.to_s.delete_prefix("::")]
        end

        # Yields `[class_name, member, visibility, nesting]` for every member of every class / module
        # declaration in `decls`, descending through nesting. The enclosing path is accumulated and the name
        # rendered `::`-stripped, so a `module Foo; class Bar` and a `class Foo::Bar` elsewhere key the same —
        # which is what makes a `sig/` declaration and an inline one comparable at all. `visibility` is the
        # member's own (`private def x`) or else the one the enclosing `private` / `public` section sets; a
        # singleton method takes no section, as in Ruby. `nesting` is the declaration names exactly as
        # written, outermost first, joined by `/` (`Foo/Bar` against `Foo::Bar`): a mixin's relative name
        # resolves through it, so {MemberConsistency.member_keys} keys a mixin by it (#2440).
        def each_declared_member(decls, prefix = [], written = [], &block)
          Array(decls).each do |decl|
            next unless declaration_with_members?(decl)

            inner = declared_class_path(decl, prefix)
            nesting = written + [decl.name.to_s]
            class_name = inner.join("::")
            section = :public
            decl.members.each do |member|
              case member
              when ::RBS::AST::Members::Private then section = :private
              when ::RBS::AST::Members::Public then section = :public
              else block.call(class_name, member, member_visibility(member, section), nesting.join("/"))
              end
            end
            each_declared_member(decl.members, inner, nesting, &block)
          end
        end

        def member_visibility(member, section)
          own = member.respond_to?(:visibility) ? member.visibility : nil
          return own if own

          member.respond_to?(:kind) && member.kind == :singleton ? :public : section
        end

        def declaration_with_members?(decl)
          (decl.is_a?(::RBS::AST::Declarations::Module) || decl.is_a?(::RBS::AST::Declarations::Class)) &&
            decl.respond_to?(:members)
        end

        # {MemberConsistency.member_method_keys} — the `[method_name, kind]` pairs a member contributes to a
        # definition build, which is what decides whether two members collide.
        def member_method_keys(member)
          MemberConsistency.member_method_keys(member)
        end

        # {MemberConsistency.member_keys} — the method keys plus an instance variable's and a mixin's (#2440),
        # which is what the inline-vs-`sig/` consistency rule indexes and strips by.
        def member_keys(member, nesting = nil)
          MemberConsistency.member_keys(member, nesting)
        end

        # A class / module declaration header, as the pre-filter in {.signature_member_index} reads it out of
        # synthesized RBS text.
        INLINE_DECLARATION_NAME = /^[ \t]*(?:class|module)[ \t]+([A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*)/
        private_constant :INLINE_DECLARATION_NAME

        # Every `::`-separated segment of every class / module name the inline sources declare, read off the
        # synthesized TEXT rather than a parse: the set only has to be a SUPERSET (it feeds the pre-filter),
        # and a regexp over the handful of annotated files is far cheaper than parsing them a second time.
        # Entries {.add_virtual_rbs} would skip are skipped here too — an empty or invalid-UTF-8 contribution
        # declares nothing, and `String#scan` raises `ArgumentError` on invalid bytes rather than returning
        # no match.
        def inline_declared_name_segments(virtual_rbs)
          virtual_rbs.each_with_object(Set.new) do |(_name, content), acc|
            content = content.to_s
            next if content.empty? || invalid_encoding?(content)

            merge_declared_segments(content, acc)
          end
        end

        # Adds every `::` segment of every class / module header in `content` to `segments`. The pattern has
        # one capture group, which every match fills.
        def merge_declared_segments(content, segments)
          content.scan(INLINE_DECLARATION_NAME) { segments.merge(Regexp.last_match(1).to_s.split("::")) }
        end

        # One project signature file's text, or nil when it is unreadable or not valid UTF-8.
        def read_signature_text(file)
          content = File.read(file, encoding: "UTF-8")
          invalid_encoding?(content) ? nil : content
        rescue *UnreadableSignature::ERRORS
          nil
        end

        # The declarations of already-read RBS text, or nil when it does not parse. The twin of
        # {.parse_signature_file} for content the caller already holds (a synthesized virtual source, or a
        # signature file the pre-filter has just read).
        def parse_signature_source(name, content)
          _buffer, _directives, decls = ::RBS::Parser.parse_signature(
            ::RBS::Buffer.new(name: name.to_s, content: content)
          )
          decls
        rescue ::RBS::BaseError
          nil
        end

        # Per-gem `data/vendored_gem_sigs/<gem>/` directories that ship with Rigor. Each subdirectory is one
        # gem's RBS surface (the `<gem>.rbs` file is the typical content; `LICENSE.upstream` records
        # provenance). Coverage is deliberately scoped to the native-extension and "everywhere in Rails" gems
        # whose absence dominated `call.undefined-method` noise in the real-world survey at
        # `docs/notes/20260515-real-world-rails-survey.md`.
        VENDORED_GEM_SIGS_ROOT = File.expand_path(
          "../../../data/vendored_gem_sigs",
          __dir__
        ).freeze
        private_constant :VENDORED_GEM_SIGS_ROOT

        # Rigor-owned core-overlay RBS (`data/core_overlay/`). Reopens Ruby core classes to add methods
        # upstream `ruby/rbs` omits but which every concrete value answers at runtime. A direct `def` that
        # another source also declares is a `DuplicatedMethodDefinitionError`, not a precedence question, so a
        # method a project `sig/` or a later rbs is likely to declare goes on a module the class extends
        # (`process.rbs`). Public so the cache descriptor can digest these files into the env-blob key.
        CORE_OVERLAY_SIGS_ROOT = File.expand_path(
          "../../../data/core_overlay",
          __dir__
        ).freeze

        def core_overlay_sig_paths
          return [] unless File.directory?(CORE_OVERLAY_SIGS_ROOT)

          [Pathname(CORE_OVERLAY_SIGS_ROOT)]
        end

        # Rigor's capability-role catalog (`data/capability_roles/`) — the structural interfaces ADR-1 and
        # `docs/type-specification/structural-interfaces-and-object-shapes.md` name as shipped, so a
        # `%a{rigor:v1:conforms-to _ClosableStream}` written by following the specification resolves in a
        # default run instead of failing soft to an unresolved-interface row. Public for the same reason
        # {.core_overlay_sig_paths} is: the cache descriptor digests these files into the env-blob key.
        CAPABILITY_ROLES_SIGS_ROOT = File.expand_path(
          "../../../data/capability_roles",
          __dir__
        ).freeze

        def capability_role_sig_paths
          return [] unless File.directory?(CAPABILITY_ROLES_SIGS_ROOT)

          [Pathname(CAPABILITY_ROLES_SIGS_ROOT)]
        end

        # Adds the catalog to an env that already holds the project's own signatures, one INTERFACE at a
        # time, skipping any name the env already declares. Granularity is the declaration rather than the
        # file (the #610 stand-down's unit) because this one file carries five unrelated roles: a project
        # declaring `_Closable` must not also lose `_ClosableStream`.
        def add_capability_role_signatures(env)
          declared = declared_interface_names(env)
          capability_role_sig_paths.each do |dir|
            dir.children.sort.each do |file|
              next unless file.file? && file.extname == ".rbs"

              parsed = parse_signature_file(file.to_s)
              next if parsed.nil?

              buffer, directives, decls = parsed
              standing = decls.reject { |decl| declared.include?(decl.name.absolute!) }
              next if standing.empty?

              add_parsed_decls(env, buffer, directives, standing)
            end
          end
        end

        # @param env — the environment the project's signatures are already in.
        def declared_interface_names(env)
          return Set.new unless env.respond_to?(:interface_decls)

          env.interface_decls.keys.to_set
        end

        # Bundled signature sources that SUPPLEMENT a stdlib library's own declarations rather than stand
        # alone: each re-opens a class the named `RBS::EnvironmentLoader` library declares with a mixin
        # (`CGI::QueryExtension`), a superclass (`Prism::Result`), or an `| ...` overload continuation
        # (`StringScanner#[]`, `Resolv#initialize`). Loading one into an environment built WITHOUT its
        # library does not fail the env build — `RBS::DefinitionBuilder` raises later
        # (`NoMixinFoundError` / `NoSuperclassFoundError` / `InvalidOverloadMethodError`), Rigor fails soft,
        # and the WHOLE re-opened class silently degrades to `Dynamic[top]` (issue #299's narrow-environment
        # tail). So each supplement is loaded ONLY when its library actually resolved; in production every
        # gating library is in `Environment::DEFAULT_LIBRARIES`, so the full environment is unchanged.
        #
        # `core_overlay/pathname.rbs` also carries an `| ...` continuation but is deliberately NOT listed:
        # its base (`Pathname#expand_path`) lives in rbs's `core/pathname.rbs` on every supported rbs
        # release (3.10 / 4.0 / 4.1), so the continuation is safe — and applicable — with no library loaded.
        # `core_overlay/string_io.rbs` re-opens a class the `stringio` library declares yet is NOT listed
        # either: `RBS::EnvironmentLoader#load` adds that library itself whenever it loads core (rbs 3.7+),
        # and earlier releases declare `StringIO` in core, so gating would only drop its `Enumerable` mixin
        # where `StringIO` is present anyway.
        #
        # Keyed by `data/vendored_gem_sigs/` directory basename.
        LIBRARY_SUPPLEMENT_VENDORED_DIRS = {
          "cgi" => "cgi",
          "prime" => "singleton",
          "prism" => "prism"
        }.freeze
        private_constant :LIBRARY_SUPPLEMENT_VENDORED_DIRS

        # `data/vendored_gem_sigs/` directories that fill a hole only one `prism` release line has, keyed by
        # directory basename to the `prism` version requirement they load under. Prism 2.0 ships complete RBS
        # (its CHANGELOG, "Prism now ships accurate and complete RBS and RBI definitions"): it declares
        # `ParseResult#mark_newlines!` and the `StringQuery` singleton predicates itself and removed
        # `ParseResult#attach_comments!`, so the 1.x supplement would duplicate members and degrade the whole
        # class (`DuplicatedMethodDefinitionError`). The `prism` library RBS resolves is the gem the analyzer
        # itself runs on, so `Prism::VERSION` decides; the env-cache key carries it
        # ({Cache::RbsDescriptor.prism_gem_entry}). A String, not a `Gem::Requirement`, for `Ractor.shareable?`.
        PRISM_LINE_VENDORED_DIRS = { "prism" => "< 2.0" }.freeze
        private_constant :PRISM_LINE_VENDORED_DIRS

        # Keyed by `data/core_overlay/` file basename. Files not listed here re-open Ruby-core classes (or
        # add self-contained declarations) and stay unconditional.
        LIBRARY_SUPPLEMENT_CORE_OVERLAYS = {
          "resolv.rbs" => "resolv",
          "string_scanner.rbs" => "strscan",
          "bigdecimal.rbs" => "bigdecimal",
          "uri.rbs" => "uri",
          "json.rbs" => "json"
        }.freeze
        private_constant :LIBRARY_SUPPLEMENT_CORE_OVERLAYS

        # `data/core_overlay/` files that fill a hole only one `rbs` release line has, keyed by file basename
        # to the `rbs` version requirement they load under: each declares methods or overloads a later line
        # declares upstream. The env-cache key already carries `RBS::VERSION` ({Cache::RbsDescriptor.rbs_gem_entry}),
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
          "env.rbs" => "< 4.4",
          "gc.rbs" => "< 4.4",
          "integer.rbs" => "< 4.4",
          "io_buffer.rbs" => "< 4.4",
          "kernel.rbs" => "< 4.4",
          "match_data.rbs" => "< 4.4",
          "module.rbs" => "< 4.4",
          "proc.rbs" => "< 4.4",
          "range_clamp.rbs" => "< 4.4",
          "source_range.rbs" => "< 4.4",
          "string.rbs" => "< 4.4"
        }.freeze
        private_constant :RBS_LINE_CORE_OVERLAYS

        # `data/core_overlay/` files that are an `| ...` continuation of a method not every core declares, keyed by
        # file basename to `[core file, class, instance method]`. Such a file loads only where the core being loaded
        # declares that method in that file: with no base, `InvalidOverloadMethodError` degrades the whole class to
        # `Dynamic[top]`. The core is asked, not `RBS::VERSION`, because `core_root:` replaces the `rbs` gem's core
        # (issues #2517, #4189). The answer is a function of the core's files and the `rbs` version, both of which the
        # env-cache key already digests.
        CORE_CONTINUATION_OVERLAYS = Ractor.make_shareable(
          {
            # Issue #1712 — `Range#%` first appears in rbs core at 3.6.
            "range_percent.rbs" => ["range.rbs", "Range", :%],
            # Issue #4189 — Ruby 4.1's methods, which rbs 4.4.0 declares more narrowly than CRuby behaves.
            "io_buffer_rbs44.rbs" => ["io/buffer.rbs", "IO::Buffer", :bit_count],
            "proc_rbs44.rbs" => ["proc.rbs", "Proc", :refined]
          }
        )
        private_constant :CORE_CONTINUATION_OVERLAYS

        # Issue #3954 — true on the rbs lines whose `DefinitionBuilder` resolves member types lazily
        # (4.3+): no eager `NoTypeFoundError` for an unresolvable member type, so the post-build check
        # in {#reject_unresolved_definition} must supply what the builder stopped doing. A constant,
        # not a memoised module ivar: the version cannot change mid-run, and a shareable `true`/`false`
        # needs no slot (ADR-129 typing-state closure).
        LAZY_BUILDER_LINE = Ractor.make_shareable(Gem::Version.new(::RBS::VERSION) >= Gem::Version.new("4.3"))

        # Adds the Rigor-shipped signature sources to `rbs_loader`: every `data/vendored_gem_sigs/<gem>/`
        # directory, then the `data/core_overlay/` files, which fill genuine holes only (e.g. `Numeric#to_f`/
        # `to_i`/`to_r`, which upstream RBS declares on the concrete subclasses but not on the abstract `Numeric`
        # that Rigor's arithmetic-chain widening produces). Load order does not settle a conflict: a method
        # both sides declare directly raises `DuplicatedMethodDefinitionError` for the whole class. The
        # overlay is added per-file, not per-directory, because the `LIBRARY_SUPPLEMENT_CORE_OVERLAYS` and
        # `RBS_LINE_CORE_OVERLAYS` files must be gated individually.
        #
        # A directory {RequiredFeatures} gates loads only when the library list activated it (issue #1700).
        #
        # @param loaded_library_names — libraries that actually resolved on this loader.
        # @param gated_dirs — the {RequiredFeatures}-gated directory basenames this library list activates.
        #
        # @param planned — issue #2470 — the {VendoredSignaturePlan} directories, which load from the plan instead.
        def add_bundled_signatures(rbs_loader, loaded_library_names, gated_dirs = [], planned: [])
          vendored_gem_sig_paths.each do |path|
            next if planned.include?(path)

            rbs_loader.add(path: path) if vendored_dir_loads?(path, loaded_library_names, gated_dirs)
          end
          core_overlay_sig_paths.each do |dir|
            next unless dir.directory?

            dir.children.sort.each do |file|
              next unless file.file? && file.extname == ".rbs"
              next unless supplement_dependency_loaded?(LIBRARY_SUPPLEMENT_CORE_OVERLAYS, file, loaded_library_names)
              next unless rbs_line_matches?(file)
              next unless core_continuation_base?(file, rbs_loader.core_root)

              rbs_loader.add(path: file)
            end
          end
        end

        # Issue #2470 — the ungated vendored directories this build loads, planned against the signature files
        # that outrank them ({VendoredSignaturePlan}). The gated ones have their own plan (#1713).
        #
        # @param signature_files — the `signature_paths:` files a bundled plugin did not contribute: the project's
        #   own, a collection's and a gem's. A plugin's files are planned against the env instead (#2422).
        def vendored_signature_plan(loaded_library_names, signature_files, excluded = Set.new)
          roots = vendored_gem_sig_paths.select do |path|
            !RequiredFeatures.gated_dir?(path.basename.to_s) && vendored_dir_loads?(path, loaded_library_names, [])
          end
          VendoredSignaturePlan.build(roots, signature_files, excluded)
        end

        # Issue #1700 — the {RequiredFeatures}-gated directories `libraries` activates, less one whose feature
        # resolved as an RBS library here (`libraries: [prime]` on a host whose `prime` gem ships its `sig/`),
        # whose own copy is then already loaded. {.build_env_for} then keeps a directory that joined only if the
        # trial build finds it costs nothing ({.gated_trouble}). Both decisions are made inside the build, against
        # what the environment holds, so the env-cache producer — which rebuilds through it from the same inputs
        # — decides the same way.
        def loadable_gated_dirs(libraries, loaded_libraries)
          resolved = loaded_libraries.to_set(&:to_s)
          RequiredFeatures.active_dirs(libraries.map(&:to_s)).reject do |dir|
            resolved.include?(RequiredFeatures.feature_for_dir(dir))
          end
        end

        # @param path — a `data/vendored_gem_sigs/<gem>/` entry.
        # @return true when the directory exists, its supplemented library (if any) loaded, and — for a
        #   {RequiredFeatures}-gated directory — the library list activated it.
        def vendored_dir_loads?(path, loaded_library_names, gated_dirs)
          return false unless path.directory?
          return false unless supplement_dependency_loaded?(LIBRARY_SUPPLEMENT_VENDORED_DIRS, path,
                                                            loaded_library_names)
          return false unless prism_line_matches?(path)

          basename = path.basename.to_s
          !RequiredFeatures.gated_dir?(basename) || gated_dirs.include?(basename)
        end

        # @param supplements — basename → gating library map.
        # @param path — the vendored directory or overlay file to test.
        # @param loaded_library_names — libraries that actually resolved on this loader.
        # @return true when `path` carries no library dependency, or its library loaded.
        def supplement_dependency_loaded?(supplements, path, loaded_library_names)
          library = supplements[path.basename.to_s]
          library.nil? || loaded_library_names.include?(library)
        end

        # @param path — a `data/vendored_gem_sigs/<gem>/` entry.
        # @return true when `path` is not tied to a `prism` release line, or the running `prism` is on its line.
        def prism_line_matches?(path)
          requirement = PRISM_LINE_VENDORED_DIRS[path.basename.to_s]
          requirement.nil? || Gem::Requirement.new(requirement).satisfied_by?(Gem::Version.new(::Prism::VERSION))
        end

        # @param path — a `data/core_overlay/` file.
        # @return true when `path` is not tied to an `rbs` release line, or the running `rbs` is on its line.
        def rbs_line_matches?(path)
          requirement = RBS_LINE_CORE_OVERLAYS[path.basename.to_s]
          requirement.nil? || Gem::Requirement.new(requirement).satisfied_by?(Gem::Version.new(::RBS::VERSION))
        end

        # @param path — a `data/core_overlay/` file.
        # @param core_root — the core directory the build loads, or nil when it loads none.
        # @return true when `path` continues no core method, or `core_root` declares the one it continues.
        def core_continuation_base?(path, core_root)
          file, class_name, method_name = CORE_CONTINUATION_OVERLAYS[path.basename.to_s]
          return true if file.nil?
          return false if core_root.nil?

          parsed = parse_signature_file(core_root.join(file).to_s)
          !parsed.nil? && declares_instance_method?(parsed.last, nil, class_name, method_name)
        end

        # Whether `decls` hold a `def` of `class_name#method_name`.
        #
        # @param namespace — the name of the declaration `decls` are nested in, or nil at the top level.
        def declares_instance_method?(decls, namespace, class_name, method_name)
          decls.any? do |decl|
            next false unless decl.respond_to?(:members)

            name = decl.name.to_s
            full = namespace && !name.start_with?("::") ? "#{namespace}::#{name}" : name.delete_prefix("::")
            next declares_instance_method?(decl.members, full, class_name, method_name) unless full == class_name

            decl.members.any? do |member|
              member.is_a?(::RBS::AST::Members::MethodDefinition) && member.name == method_name && member.instance?
            end
          end
        end

        # Rigor-owned per-gem RBS overlays (`data/gem_overlay/<gem>/`), ADR-72. Unlike the unconditional
        # `core_overlay`, each gem's overlay is loaded only when that gem is locked in the project's
        # Gemfile.lock AND {Environment.for_project} finds its coverage source overlay-eligible
        # ({Environment::GEM_OVERLAY_COVERAGE_SOURCES} — `:missing` for every overlay but addressable's
        # `:rbs_collection` correction, #2857) with no reachable plugin twin; this method receives the
        # already-filtered gem-name set. One directory per gem name keeps the membership check a cheap
        # `File.directory?`.
        GEM_OVERLAY_SIGS_ROOT = File.expand_path(
          "../../../data/gem_overlay",
          __dir__
        ).freeze

        # @param gem_names — overlay-eligible Gemfile.lock gem names (the caller filters to the
        #   coverage-source-eligible, no-conflicting-plugin set).
        # @return the bundled overlay directory for each gem that ships one; empty when
        #   none match or the overlay root is absent.
        def gem_overlay_sig_paths(gem_names)
          return [] unless File.directory?(GEM_OVERLAY_SIGS_ROOT)

          gem_names.filter_map do |name|
            dir = File.join(GEM_OVERLAY_SIGS_ROOT, name.to_s)
            Pathname(dir) if File.directory?(dir)
          end
        end

        # @param path — typically an entry from an {RbsLoader} instance's
        #   {#signature_paths}.
        # @return whether `path` sits under the bundled gem-overlay root — the prefix half of
        #   "this run loaded a `data/gem_overlay/` directory". Callers needing ONE gem's overlay ask
        #   {.gem_overlay_sig_paths} for that gem's directory instead: `signature_standdowns` uses this
        #   to recognise overlay rows across every gem, while `ReceiverPredicates.gem_overlay_loaded?` keys on
        #   the activesupport overlay alone (#3041 — a project can load the addressable overlay without
        #   the activesupport one, and only the latter may open `ActiveSupport::Duration` /
        #   `ActiveSupport::Concern`). `GEM_OVERLAY_SIGS_ROOT` is defined inside this `class << self`
        #   block, so it is reachable from here directly but NOT as `RbsLoader::GEM_OVERLAY_SIGS_ROOT`
        #   from outside — this method is the public seam callers outside this class use instead of
        #   reaching for the constant themselves.
        def under_gem_overlay_root?(path)
          path.to_s.start_with?("#{GEM_OVERLAY_SIGS_ROOT}/")
        end

        # The twin of {.under_gem_overlay_root?}, for the OTHER copy of the same declarations. ADR-72 ships
        # each overlay's surface twice — as `data/gem_overlay/<gem>/` and as the opt-in plugin's own `sig/` —
        # and a project can reach the second WITHOUT the plugin registry, by naming it in `signature_paths:`
        # (issue #672). Two callers ask, for different reasons:
        #
        # - `Environment.gem_overlay_paths` asks per gem, so the overlay stands down instead of loading
        #   alongside the twin and collapsing every class they share;
        # - `ReceiverPredicates.gem_overlay_loaded?` asks across all of them, because the twin's `sig/` carries no
        #   plugin manifest, so `open_receivers:` cannot protect the partial `ActiveSupport::Duration`
        #   declaration it nonetheless loads.
        #
        # **Both ask what an entry LOADS, not what it looks like.** Comparing path strings is wrong in both
        # directions, and the false-positive direction is the expensive one: an entry naming the twin's
        # `.rbs` FILE, or a subdirectory of the twin that does not exist, matches as a string while the
        # loader reads nothing from it ({.project_sig_files} takes directories only — the same fact
        # {Rigor::SignaturePathAudit} reports as `:not_directory` / `:missing`). Standing an overlay down for
        # those leaves the project with NEITHER copy, so ordinary `3.minutes` draws `call.undefined-method`
        # on correct code. The quiet direction is the mirror: a symlink to the twin, or a case-variant
        # spelling of it where the filesystem folds case, loads the twin while matching no prefix. Asking
        # {.project_sig_files} for the twin's files and canonicalising both sides answers both.
        #
        # Lives here rather than on {Rigor::Environment} because it is an internal seam, not ADR-2 public
        # API: `spec/rigor/public_api_drift_spec.rb` pins `Environment`'s singleton surface, and a predicate
        # two call sites share is not a promise to plugin authors. Here it sits beside the overlay-side
        # answer to the very same question, on the class that already owns the overlay's layout
        # ({GEM_OVERLAY_SIGS_ROOT}, {.gem_overlay_sig_paths}).
        #
        # @param signature_paths — typically an {RbsLoader} instance's
        #   {#signature_paths}. Takes the whole list rather than one entry so the twin's file set resolves
        #   once per question — `CheckRules` asks it per `ActiveSupport::Duration` receiver.
        def gem_overlay_twin_signatures_loaded?(signature_paths)
          # `GEM_OVERLAY_PLUGIN_IDS` is ADR-72 eligibility policy and stays owned by `Environment`; it is
          # read here only to enumerate which bundled plugins HAVE an overlay twin.
          GEM_OVERLAY_PLUGIN_IDS.each_value.any? do |plugin_id|
            bundled_overlay_twin_signatures_loaded?(plugin_id, signature_paths)
          end
        end

        # The per-plugin half of {.gem_overlay_twin_signatures_loaded?}. `Environment` owns the gem → plugin
        # id mapping and passes the id; this resolves the id to the engine's own bundled `sig/` and answers
        # the filesystem question.
        #
        # @param plugin_id — a manifest id, e.g. `"activesupport-core-ext"`.
        def bundled_overlay_twin_signatures_loaded?(plugin_id, signature_paths)
          return false if signature_paths.nil? || signature_paths.empty?

          # In-method for the reason `Plugin::FirstParty` documents at its own `require`: the plugin
          # subsystem's load graph reaches back into the environment, and only the overlay path calls this —
          # a run with no eligible overlay gem never pays them.
          require_relative "../plugin/first_party"
          require_relative "../plugin/loader"
          twin = Plugin::Loader.bundled_plugin_sig_path("#{Plugin::FirstParty::GEM_PREFIX}#{plugin_id}")
          return false unless twin

          twin_files = project_sig_files([twin]).filter_map { |file| canonical_real_path(file) }
          return false if twin_files.empty?

          signature_paths.any? { |entry| signature_entry_loads?(entry, twin_files) }
        end

        def vendored_gem_sig_paths
          return [] unless File.directory?(VENDORED_GEM_SIGS_ROOT)

          Dir.children(VENDORED_GEM_SIGS_ROOT).map do |gem_dir|
            Pathname(File.join(VENDORED_GEM_SIGS_ROOT, gem_dir))
          end
        end

        # Gem names whose RBS ships under `data/vendored_gem_sigs/<gem>/`. The directory walk is the source
        # of truth (the `README.md` sibling is not a gem and is excluded). Callers building the RBS env use
        # this set to drop the matching `rbs collection install` directory before it double-declares against
        # the vendored copy — the same hazard `DEFAULT_LIBRARIES` creates for stdlib-extracted gems. See
        # `RbsCollectionDiscovery`'s `skip_gem_names:`.
        def vendored_gem_names
          return [] unless File.directory?(VENDORED_GEM_SIGS_ROOT)

          Dir.children(VENDORED_GEM_SIGS_ROOT).reject do |child|
            File.file?(File.join(VENDORED_GEM_SIGS_ROOT, child))
          end
        end

        # Everything below is internal to {.bundled_overlay_twin_signatures_loaded?}. `private` (not
        # `private_class_method`) because inside `class << self` these are instance methods of the
        # singleton class; `private_class_method` looks for them one level further out and raises NameError
        # at load. Placed last so the modifier cannot capture a method that is meant to be reachable.
        private

        # Issue #3472 — the regular-file refusal of {.project_sig_files}, behind the same `defined?` guard
        # as `Baseline.load`'s: the gate lives on {Configuration::Loader}, which the umbrella loads before
        # the environment in every real run, and this file stays loadable without it.
        def refuse_non_regular_signature_files(files)
          configured = defined?(::Rigor::Configuration) &&
                       ::Rigor::Configuration.respond_to?(:refuse_non_regular_file!)
          return unless configured

          files.each do |file|
            ::Rigor::Configuration.refuse_non_regular_file!(file, kind: "signature")
          end
        end

        # Whether one `signature_paths:` entry is a directory the loader would read one of `twin_files`
        # from. Both sides are canonicalised first, which is what makes a symlinked or case-variant
        # spelling of the twin answer the same as the twin itself.
        def signature_entry_loads?(entry, twin_files)
          dir = canonical_real_path(entry)
          return false unless dir && File.directory?(dir)

          prefix = "#{dir}#{File::SEPARATOR}"
          twin_files.any? { |file| file.start_with?(prefix) }
        end

        # `File.realpath` rather than `File.expand_path`: it resolves symlinks and, on a case-insensitive
        # filesystem, the on-disk spelling — the two ways a path can reach the twin's files without looking
        # like it. It raises for a path that does not exist, which is the answer we want (an entry that
        # resolves to nothing loads nothing), so the rescue returns nil rather than falling back to a
        # lexical expansion that would resurrect the string match.
        def canonical_real_path(path)
          File.realpath(path.to_s)
        rescue SystemCallError
          nil
        end
      end

      attr_reader :libraries, :signature_paths, :cache_store, :virtual_rbs, :deferred_signature_paths,
                  :project_signature_paths, :core_root, :subordinate_signature_paths, :library_signature_paths,
                  :collection_root

      # @param libraries — stdlib library names to load on top of core (e.g.,
      #   `["pathname", "json"]`). Empty by default. Each entry MUST correspond to a directory under the
      #   `rbs` gem's `stdlib/` tree; unknown names are silently dropped on environment build (the underlying
      #   `RBS::EnvironmentLoader` raises and we fail-soft).
      # @param signature_paths — additional directories of `.rbs` files to load
      #   (typically the project's `sig/` tree). Non-existent or non-directory paths are filtered out at
      #   build time so the loader stays robust to fixtures and bare repositories.
      # @param cache_store — the persistent cache the loader threads through to
      #   `RbsEnvironment`, `RbsKnownClassNames`, `RbsConstantTable`, `RbsClassAncestorTable`, and
      #   `RbsClassTypeParamNames` producers. Pass `nil` (the default) to skip caching; the runner threads
      #   its own Store through here when enabled.
      # @param virtual_rbs — ADR-32 WD4 — `[virtual_filename, rbs_source]` pairs
      #   synthesised from project source by a plugin's `Manifest#source_rbs_synthesizer`. Merged into the
      #   env after `signature_paths:` and the vendored stubs. Pass `[]` (the default) when no
      #   synthesizer-emitting plugin is loaded.
      # @param deferred_signature_paths — the subset of `signature_paths:` a bundled plugin
      #   contributed (issue #610): loaded last and allowed to stand down against a colliding generic
      #   arity. Read back by the env-cache producer, which rebuilds the env from the loader's readers on
      #   a miss — a list it cannot read is a stand-down that runs only on a `--no-cache` build.
      # @param core_root — issue #2517 — a directory loaded in place of the `rbs` gem's `core/`, or nil (the
      #   default) for that core. Validated here, so a bad selection fails at construction ({CoreRoot.validate!}).
      # @param subordinate_signature_paths — issue #2978 — the subset of `signature_paths:` that stands down member by
      #   member to the rest of it (a bundle gem's `rbs collection` copy, behind the gem's own `sig/`).
      # @param library_signature_paths — issues #3030 / #3044 — the subset of `signature_paths:` that are `rbs
      #   collection` gem directories or bundled gems' `sig/`, read by {.project_sig_files}' library rule.
      # @param collection_root — issue #3481 — the collection install root (`rbs_collection.lock.yaml`'s `path:`),
      #   whether or not it exists: the run descriptor lists its gem directories so an empty one appearing or
      #   disappearing moves the validation.
      def initialize(libraries: [], signature_paths: [], cache_store: nil, virtual_rbs: [], # rubocop:disable Metrics/ParameterLists
                     deferred_signature_paths: [], project_signature_paths: [], required_features: [], core_root: nil,
                     subordinate_signature_paths: [], library_signature_paths: [], collection_root: nil)
        @core_root = core_root.nil? ? nil : CoreRoot.validate!(core_root)
        CoreRoot.reject_overlap!(@core_root, project_signature_paths) if @core_root
        @libraries = libraries.map(&:to_s).freeze
        @signature_paths = signature_paths.map { |p| Pathname(p) }.freeze
        assign_reopen_inputs(project_signature_paths, required_features)
        assign_partition(deferred_signature_paths, subordinate_signature_paths, library_signature_paths,
                         collection_root)
        @cache_store = cache_store
        @virtual_rbs = virtual_rbs.map { |name, content| [name.to_s.dup.freeze, content.to_s.dup.freeze].freeze }.freeze
        # Per-loader memoization bucket. Held as a single mutable Hash so the loader instance itself can be
        # `.freeze`d (per ADR-15 reflection-facade contract) without losing the lazy-memo behaviour. Slots are
        # created on first use by the `@state[:name]` readers below, so there is no fixed list.
        # Constructed via `Hash.new` (NOT a `{ ... }` literal) so Rigor's `HashShape` narrowing doesn't
        # infer a fixed key set from the initial state and fold post-initial slot reads (e.g.
        # `@state[:env_loaded]`) to a constant `nil`.
        @state = Hash.new # rubocop:disable Style/EmptyLiteral
        @instance_definition_cache = {}
        @singleton_definition_cache = {}
        @class_known_cache = {}
        @receiver_surface_cache = {}
        @hierarchy = RbsHierarchy.new(self)
      end

      # The enclosing namespaces {.synthesize_missing_namespaces} had to invent because the project's
      # `signature_paths:` RBS declared qualified names (`class Foo::Bar`) without ever declaring `Foo`.
      # Recovered by scanning the built env for class/module entries whose every declaration originated from
      # the synthetic buffer, so the answer survives the marshalled-env cache (where no build-time collector
      # would). Returns `::`-stripped names, shallowest-first. Empty for a well-formed sig set (the common
      # case) and whenever the env failed to build.
      def synthesized_namespaces
        names_synthesized_in(SYNTHETIC_NAMESPACE_BUFFER)
      end

      # The project `signature_paths:` files that were QUARANTINED this run (they do not parse, so
      # {RbsLoader.add_project_signatures} skipped them to keep the rest of the env alive), as
      # `[absolute_path, first_error_line]` pairs. Memoised per loader: the detection re-parses only the user's
      # own `sig/` set, but every consumer (the `rbs.coverage.quarantined-signature` diagnostic, `rigor doctor`,
      # the stderr banner) reads it, and a cache HIT reaches it too — the env was built with the file already
      # quarantined, so the condition is invisible in the cached env itself.
      #
      # @return empty when every `signature_paths:` file parses.
      def quarantined_signatures
        @state[:quarantined] ||= begin
          parse_quarantined = self.class.quarantined_project_signatures(@signature_paths, @library_signature_paths)
          collision_quarantined = self.class.collision_quarantined_project_signatures(
            @state[:env], @signature_paths, @library_signature_paths
          )
          parse_paths = parse_quarantined.to_set { |path, _note| path }
          # Issue #610 — a deferred file that STOOD DOWN is absent from the env by design, which is exactly
          # what the collision derivation reads as "quarantined". Derived from the same env, so a cache HIT
          # excludes it too; {#signature_standdowns} is where it is reported instead.
          stood_down = self.class.deferred_standdowns(@state[:env], @deferred_signature_paths).to_set(&:first)
          (
            parse_quarantined +
            collision_quarantined.reject do |entry|
              parse_paths.include?(entry[0]) || stood_down.include?(entry[0])
            end
          ).freeze
        end
      end

      # Issue #610 — plugin-contributed signature files that stood down against a colliding generic arity,
      # as `[absolute_path, class_name, existing_arity, incoming_arity, existing_file]`. Empty whenever no
      # plugin sig collides, which is every project that has not run `rbs collection install` for a gem a
      # bundled plugin also declares. Reported as `rbs.coverage.plugin-signature-stood-down` (`:info`); the
      # same file MUST NOT also appear in {#quarantined_signatures}.
      #
      # Issue #2422 — followed by the members a deferred file that did load left out because another source
      # declares them ({.deferred_member_standdowns}), one row each.
      #
      # Issue #2974 — a gem overlay's rows are left out: the overlay is Rigor's own default, deferred so it stands
      # down to any source that declares the same thing, and that is not news to report (#2470's reasoning).
      def signature_standdowns
        @state[:signature_standdowns] ||= (
          self.class.deferred_standdowns(env, @deferred_signature_paths) +
          self.class.deferred_member_standdowns(env, @deferred_signature_paths)
        ).reject { |row| self.class.under_gem_overlay_root?(row.first) }.freeze
      end

      # Issue #1713 — what stood down from each {RequiredFeatures}-gated vendored directory this loader's library
      # list activated, as {GatedSignaturePlan.standdowns} reports it: `[dir, [[declaration, cause_file, reason],
      # ...], whole]`. Derived from the final env, so a cache HIT reports what the cold build decided. Empty, without
      # building the env, when no gated directory is active; empty too for a directory whose feature resolved as
      # an RBS library, which the build never loads ({.loadable_gated_dirs}).
      def vendored_standdowns
        @state[:vendored_standdowns] ||= derive_vendored_standdowns.freeze
      end

      def derive_vendored_standdowns
        names = @libraries.map(&:to_s)
        roots = RequiredFeatures.active_dirs(names).uniq.each_with_object({}) do |dir, acc|
          acc[dir] = self.class.gated_dir_root(dir) unless gated_feature_resolved?(dir, names)
        end
        return [] if roots.empty?

        GatedSignaturePlan.standdowns(env, roots, signature_files)
      end
      private :derive_vendored_standdowns

      def gated_feature_resolved?(dir, library_names)
        feature = RequiredFeatures.feature_for_dir(dir)
        library_names.include?(feature) && RBS::EnvironmentLoader.new.has_library?(library: feature, version: nil)
      end
      private :gated_feature_resolved?

      # Issue #735 — the class / module names whose PRIMARY declaration lives under the project's own
      # `signature_paths:`, top-level prefix stripped ("::Admin::Widget" reads back as "Admin::Widget").
      #
      # The distinction it exists to draw: a BUNDLED declaration (core, stdlib, a gem's RBS) is
      # authoritative about its class, so a project `def` on that class is a monkey-patch and ADR-17 has
      # the analyzer report it rather than adopt it. A declaration the project wrote itself — by hand or
      # through `rigor sig-gen --write` — is a sidecar of the same source tree, and a `def` in another of
      # the project's own files is not a monkey-patch, just the second file of an ordinary class. Reading
      # a partial sidecar as authoritative made `sig-gen --write` on redmine report 5.9x more
      # `call.undefined-method` than the same project with no `sig/` at all.
      #
      # A class declared only by RBS synthesized from the project's own source joins the set too
      # ({#inline_only_entry?}, issue #1934).
      #
      # Memoised per loader: one pass over `class_decls` (~1-2k entries), and every consumer is a check
      # rule on the analysis hot path. Attribution is by buffer NAME, which survives the ADR-54 environment
      # cache since #725 — an environment blob written before that carries the `<cached>` sentinel instead,
      # which lands every class outside this set and leaves the pre-#735 behaviour, never a new silence.
      def project_declared_classes
        @state[:project_declared_classes] ||= build_project_declared_classes
      end

      def build_project_declared_classes
        environment = env
        return Set.new.freeze if environment.nil?

        project_files = signature_files
        virtual_names = @virtual_rbs.to_set(&:first)
        return Set.new.freeze if project_files.empty? && virtual_names.empty?

        names = environment.class_decls.each_with_object(Set.new) do |(rbs_name, entry), acc|
          next unless self.class.project_entry?(entry, project_files) ||
                      inline_only_entry?(entry, virtual_names, project_files)

          acc << rbs_name.to_s.delete_prefix("::")
        end
        names.freeze
      rescue ::RBS::BaseError
        Set.new.freeze
      end
      private :build_project_declared_classes

      # Issue #1934 — a class whose every declaration a source RBS synthesizer (`rigor-rbs-inline`) wrote from
      # the project's own `.rb` files is the project's as much as a `sig/` sidecar is: the declaration is the
      # inline comments of the source under analysis, so a method another project file adds to the class (a
      # plain `def`, or an `alias_method` whose target the inline declaration names) is the second file of an
      # ordinary class, not an ADR-17 monkey-patch. Reading the synthesized RBS as bundled reported
      # `alias_method :title, :label` from another file while the `alias` keyword, which upstream translates,
      # read clean.
      #
      # EVERY declaration, not only the primary one, and only virtual or `sig/` buffers: a core, stdlib or gem
      # class an inline-annotated file reopens (`class String` with a `#:` method) keeps its bundled
      # declaration, and a project `def` on it stays the monkey-patch ADR-17 reports. A declaration whose
      # buffer cannot be attributed (the pre-#725 `<cached>` sentinel) fails the test, which keeps the
      # pre-#1934 reading.
      def inline_only_entry?(entry, virtual_names, project_files)
        return false if virtual_names.empty?

        project_authored_entry?(entry, virtual_names, project_files)
      end
      private :inline_only_entry?

      # Every declaration of `entry` sits in a project `sig/` file or in RBS synthesized from the project's
      # source; a declaration whose buffer cannot be attributed fails the test.
      def project_authored_entry?(entry, virtual_names, project_files)
        buffers = self.class.entry_declarations(entry).map { |decl| self.class.declaration_buffer_name(decl) }
        return false if buffers.empty? || buffers.any?(&:nil?)

        buffers.all? { |name| virtual_names.include?(name) || project_files.include?(File.absolute_path(name)) }
      end
      private :project_authored_entry?

      # Issue #2174 — true when every RBS declaration of `class_name` is the project's own (rbs-inline `#:`
      # annotations, or a file under the configured `signature_paths:`) and its root constant belongs to a library
      # Ruby ships ({RubyLibraryRoots}) that the project's source requires ({RequiredFeatures.features_of}). Such
      # a declaration reopens a library class whose real signatures did not load (`class Matrix` with one
      # annotated method beside `require "matrix"`, and no `matrix` RBS), so it lists only the methods the
      # project added: the class's surface is not enumerable from it, and a call it omits is not evidence of an
      # undefined method. A library whose RBS did load contributes a declaration of its own (core, stdlib, a gem's
      # `sig/`, an rbs collection, a plugin's `sig/`), which takes the class out of this predicate. A project
      # class that shares a required library's root name declines too; that is the accepted cost.
      def ruby_library_reopen?(class_name)
        name = class_name.to_s.delete_prefix("::")
        return false if @required_features.empty? || !project_authored_classes.include?(name)

        segments = ruby_library_roots[name.split("::").first]
        !segments.nil? && @required_features.any? { |feature| segments.include?(feature.split("/").first) }
      end

      def ruby_library_roots
        @state[:ruby_library_roots] ||= RubyLibraryRoots.shared
      end

      # Issues #3030 / #3044 — every `.rbs` file this loader reads from its `signature_paths:`, the `_`-prefixed
      # directories of its library directories left out ({.project_sig_files}).
      def signature_files
        self.class.project_sig_files(@signature_paths, @library_signature_paths)
      end
      private :signature_files

      # Issue #610 — the subset of `signature_paths:` a bundled PLUGIN contributed. Loaded last and allowed to stand
      # down against a colliding generic arity ({.add_deferred_signatures}). Issue #2978 — and the subset that stands
      # down member by member to the rest. Issue #3044 — and the subset read by the library rule. Every entry of each is
      # also in `@signature_paths`, so the env cache descriptor already digests these files.
      def assign_partition(deferred_signature_paths, subordinate_signature_paths, library_signature_paths,
                           collection_root)
        @deferred_signature_paths = deferred_signature_paths.map { |p| Pathname(p) }.freeze
        @subordinate_signature_paths = subordinate_signature_paths.map { |p| Pathname(p) }.freeze
        @library_signature_paths = library_signature_paths.map { |p| Pathname.new(p).freeze }.freeze
        # Issue #3481 — the collection install root, kept whole-run so the run descriptor can list
        # its gem directories whether or not any exists yet.
        @collection_root = collection_root.nil? ? nil : Pathname(collection_root.to_s)
      end

      # Issue #2174 — the subset of `signature_paths:` the user configured (every entry is also in
      # `@signature_paths`), and the features the project's source requires: read only by
      # {#ruby_library_reopen?}.
      def assign_reopen_inputs(project_signature_paths, required_features)
        @project_signature_paths = project_signature_paths.map { |p| Pathname(p) }.freeze
        @required_features = required_features.map { |feature| feature.to_s.dup.freeze }.freeze
      end
      private :assign_reopen_inputs
      private :ruby_library_roots

      # Issue #2438 — true when every RBS declaration of `class_name` is the project's own
      # ({#project_authored_classes}) and none of them declares a member of the class itself: no method, attribute,
      # alias or mixin, only nested class / module / constant / type declarations (and variable or visibility
      # lines, which add no method). `rigor sig-gen --write` writes exactly this for a namespace whose source
      # lists no methods of its own (`module NS; class Foo; …; end; end`), while the namespace's methods live
      # where the generator cannot see them: a file outside `paths:`, a mixin, a hook. Such a declaration
      # names the class without describing its surface. Bundled (core, stdlib, gem) declarations never count.
      def memberless_project_class?(class_name)
        memberless_project_classes.key?(class_name.to_s.delete_prefix("::"))
      end

      # The superclass a member-less project declaration of `class_name` writes (`class Poll < ::ApplicationRecord`),
      # as RBS spells it (rooted), or nil when none of its declarations writes one or the class is not member-less.
      def memberless_project_superclass(class_name)
        memberless_project_classes[class_name.to_s.delete_prefix("::")]
      end

      def memberless_project_classes
        @state[:memberless_project_classes] ||= build_memberless_project_classes
      end
      private :memberless_project_classes

      SURFACE_MEMBERS = [
        ::RBS::AST::Members::MethodDefinition, ::RBS::AST::Members::Attribute,
        ::RBS::AST::Members::Alias, ::RBS::AST::Members::Mixin
      ].freeze
      private_constant :SURFACE_MEMBERS

      def build_memberless_project_classes
        authored = project_authored_classes
        environment = env
        return {}.freeze if authored.empty? || environment.nil?

        environment.class_decls.each_with_object({}) do |(rbs_name, entry), acc|
          name = rbs_name.to_s.delete_prefix("::")
          next unless authored.include?(name)

          decls = self.class.entry_declarations(entry)
          acc[name] = declared_superclass_name(decls) if decls.none? { |decl| surface_member?(decl) }
        end.freeze
      rescue ::RBS::BaseError
        {}.freeze
      end

      def surface_member?(decl)
        members = decl.respond_to?(:members) ? decl.members : []
        members.any? { |member| SURFACE_MEMBERS.any? { |kind| member.is_a?(kind) } }
      end
      private :surface_member?

      def declared_superclass_name(decls)
        decls.filter_map { |decl| decl.respond_to?(:super_class) && decl.super_class&.name&.to_s }.first&.freeze
      end
      private :declared_superclass_name
      private :build_memberless_project_classes

      # The class / module names every one of whose declarations is the project's own
      # ({#project_authored_entry?}, which {#inline_only_entry?} asks behind its inline-only gate).
      def project_authored_classes
        @state[:project_authored_classes] ||= build_project_authored_classes
      end
      private :project_authored_classes

      def build_project_authored_classes
        environment = env
        return Set.new.freeze if environment.nil?

        # Only the user's configured `signature_paths:`: `@signature_paths` also holds plugin, gem-shipped,
        # rbs-collection and overlay directories, whose declarations are a library's own.
        project_files = self.class.project_sig_files(@project_signature_paths)
        virtual_names = @virtual_rbs.to_set(&:first)
        return Set.new.freeze if project_files.empty? && virtual_names.empty?

        environment.class_decls.each_with_object(Set.new) do |(rbs_name, entry), acc|
          acc << rbs_name.to_s.delete_prefix("::") if project_authored_entry?(entry, virtual_names, project_files)
        end.freeze
      rescue ::RBS::BaseError
        Set.new.freeze
      end
      private :build_project_authored_classes

      # Issue #527 — the class / module names whose PRIMARY declaration lives in the `rbs` gem's own
      # `core/` or `stdlib/` tree, top-level prefix stripped.
      #
      # The distinction it draws is narrower than {#project_declared_classes}'s: not "who wrote this
      # signature" but "is this Ruby's own documented surface". A core / stdlib signature is the method
      # set every negative check rule already trusts for a direct receiver of the class, which is what
      # lets a Ruby-source SUBCLASS of one resolve its inherited calls there (`RbsDispatch`'s
      # `core_stdlib_ancestor_method`). A GEM's RBS is a different claim — routinely partial, which is
      # ADR-43's whole reason for declining blanket inherited resolution — so it is deliberately outside
      # this set even when the gem ships signatures and even when it is one of {DEFAULT_LIBRARIES}
      # (`prism`, `rbs` are gems whose signatures ship with the gem, not entries of rbs's `stdlib/`).
      #
      # Attribution is by buffer NAME, the same mechanism and the same limits as
      # {#project_declared_classes}: it survives the ADR-54 environment cache, and an old blob's
      # `<cached>` sentinel lands every class OUTSIDE the set — the feature switches off rather than
      # widening, which is the direction ADR-5 wants. Memoised per loader; one pass over `class_decls`.
      def core_stdlib_classes
        @state[:core_stdlib_classes] ||= build_core_stdlib_classes
      end

      # Issue #1154 — the subset of {#core_stdlib_classes} whose primary declaration is in `core/` alone: the classes
      # the interpreter implements, as opposed to a stdlib library written in Ruby (`Logger` rewrites `@level` in
      # its `initialize`). Same attribution, same cache behaviour.
      def core_class?(class_name)
        (@state[:core_classes] ||= build_core_stdlib_classes(core_roots)).include?(class_name.to_s.delete_prefix("::"))
      end

      # Issue #2517 — the `core/` prefixes a declaration's buffer name is tested against: the selected
      # {#core_root} when there is one, which is what the environment loaded core from, else the `rbs` gem's.
      def core_roots
        @core_root ? ["#{@core_root}/".freeze].freeze : CORE_ROOTS
      end
      private :core_roots

      # {CORE_STDLIB_ROOTS} with {#core_roots} in place of the `rbs` gem's `core/`.
      def core_stdlib_roots
        return CORE_STDLIB_ROOTS unless @core_root
        return [].freeze if CORE_STDLIB_ROOTS.empty?

        (core_roots + (CORE_STDLIB_ROOTS - CORE_ROOTS)).freeze
      end
      private :core_stdlib_roots

      CORE_ROOTS = begin
        [::RBS::EnvironmentLoader::DEFAULT_CORE_ROOT].compact.map { |root| "#{root}/".freeze }.freeze
      rescue StandardError
        [].freeze
      end.freeze
      private_constant :CORE_ROOTS

      def build_core_stdlib_classes(roots = core_stdlib_roots)
        environment = env
        return Set.new.freeze if environment.nil? || roots.empty?

        names = environment.class_decls.each_with_object(Set.new) do |(rbs_name, entry), acc|
          decl = self.class.primary_decl_for(entry)
          next if decl.nil?

          path = self.class.declaration_buffer_name(decl)
          next if path.nil?

          acc << rbs_name.to_s.delete_prefix("::") if roots.any? { |root| path.start_with?(root) }
        end
        names.freeze
      rescue ::RBS::BaseError
        Set.new.freeze
      end
      private :build_core_stdlib_classes

      # True when `class_name` is declared by Ruby core or a stdlib library (see {#core_stdlib_classes}).
      def core_or_stdlib_class?(class_name)
        core_stdlib_classes.include?(class_name.to_s.delete_prefix("::"))
      end

      # Issue #2884 — true when every declaration of `method_definition` (an `RBS::Definition::Method`) is in a named
      # buffer outside the `rbs` gem's `core/` and `stdlib/` trees: a project, gem or collection signature wrote it.
      # Attributed by buffer name, as {#core_or_stdlib_class?} is; a declaration whose buffer name is lost (an old
      # environment blob's `<cached>` sentinel) answers false, which switches the caller's feature off.
      def declared_outside_core_stdlib?(method_definition)
        roots = core_stdlib_roots
        type_defs = method_definition.defs
        return false if roots.empty? || type_defs.empty?

        type_defs.all? do |type_def|
          name = self.class.declaration_buffer_name(type_def.member)
          !name.nil? && roots.none? { |root| name.start_with?(root) }
        end
      end

      # Issue #2884 — true when `method_definition`, a class's singleton `new`, is one `X.new` answers through: every
      # definition is an explicit `def self.new` (not the `new` `RBS::DefinitionBuilder` derives from `initialize`,
      # which returns the declaring class), written outside core / stdlib ({#declared_outside_core_stdlib?}), on a
      # class core / stdlib does not declare (a project signature reopening `String` does not change `String.new`).
      def honoured_singleton_new?(method_definition)
        method_definition.defs.all? { |type_def| explicit_singleton_new_member?(type_def.member) } &&
          declared_outside_core_stdlib?(method_definition) &&
          !core_or_stdlib_class?(method_definition.defined_in.to_s)
      end

      def explicit_singleton_new_member?(member)
        member.is_a?(::RBS::AST::Members::MethodDefinition) && member.name == :new && member.kind != :instance
      end
      private :explicit_singleton_new_member?

      # Issue #2884 — true when `method_definition`, a singleton `new`, answers what `Nominal[receiver]` answers for
      # every receiver that inherits it: each overload returns `instance`, untyped, `top`, `bot` or `void`, or the
      # declaring class itself, compared by its resolved full name. `self` is the receiver's class object, not its
      # instance, so it does not count. The dispatcher answers `Nominal[receiver]` for an inherited declaration this
      # holds of, and {#singleton_new_departs_from_instance?} is built from the same test, so the two cannot drift.
      def answers_instance_for_subclass?(method_definition)
        owner = method_definition.defined_in.to_s.delete_prefix("::")
        method_definition.method_types.all? do |method_type|
          returned = method_type.type.return_type
          INSTANCE_LIKE_RETURNS.any? { |base| returned.is_a?(base) } ||
            (returned.is_a?(::RBS::Types::ClassInstance) && returned.name.to_s.delete_prefix("::") == owner)
        end
      end

      INSTANCE_LIKE_RETURNS = [
        ::RBS::Types::Bases::Instance, ::RBS::Types::Bases::Any, ::RBS::Types::Bases::Top,
        ::RBS::Types::Bases::Bottom, ::RBS::Types::Bases::Void
      ].freeze
      private_constant :INSTANCE_LIKE_RETURNS

      # Issue #2884 — true when some class declares a {#honoured_singleton_new?} `new` that is not
      # {#answers_instance_for_subclass?}: only such a declaration answers a Ruby subclass with something other than
      # the `Nominal[subclass]` the dispatcher gives without one, so the dispatcher walks a subclass's ancestry, and
      # files that walk's dependency edges, only when this holds. Memoised per loader: one pass over `class_decls` for
      # the classes whose own non-core declaration writes `def self.new`, then their definitions.
      def singleton_new_departs_from_instance?
        return @state[:singleton_new_departs] if @state.key?(:singleton_new_departs)

        @state[:singleton_new_departs] = scan_singleton_new_departs
      end

      def scan_singleton_new_departs
        during_internal_demand do
          singleton_new_declarers.any? do |class_name|
            definition = singleton_method(class_name: class_name, method_name: :new)
            definition && honoured_singleton_new?(definition) && !answers_instance_for_subclass?(definition)
          end
        end
      rescue ::RBS::BaseError
        true
      end
      private :scan_singleton_new_departs

      def singleton_new_declarers
        environment = env
        roots = core_stdlib_roots
        return [] if environment.nil? || roots.empty?

        environment.class_decls.filter_map do |type_name, entry|
          declares = self.class.entry_declarations(entry).any? do |decl|
            name = self.class.declaration_buffer_name(decl)
            next false if name.nil? || roots.any? { |root| name.start_with?(root) }

            decl.members.any? { |member| explicit_singleton_new_member?(member) }
          end
          type_name.to_s if declares
        end
      end
      private :singleton_new_declarers

      # True when `class_name`'s RBS declaration is one the project wrote (see {#project_declared_classes}).
      def project_declared_class?(class_name)
        project_declared_classes.include?(class_name.to_s.delete_prefix("::"))
      end

      # Issue #1362 — the translated type of the RBS declaration of the global variable `name` (`:$stdout`, declared
      # `IO` by the core signatures), or nil when no loaded signature declares it. Translated without an alias
      # expander, as {#constant_type} translates a constant, so `$DEBUG: boolish` reads `Dynamic[top]` rather than
      # `top`.
      def global_type(name)
        global_declarations[name.to_sym]&.first
      end

      # True when `name`'s RBS declaration lives in the `rbs` gem's own `core/` or `stdlib/` tree: a global the
      # interpreter or a default library sets. Attributed by buffer name, as {#core_or_stdlib_class?} is, with the
      # same limit: an environment blob without buffer names answers false for every global.
      def core_or_stdlib_global?(name)
        global_declarations[name.to_sym]&.last || false
      end

      # `name => [type, core_or_stdlib]` for every global the environment declares; a declaration whose type
      # translates to `bot` is left out. Memoised per loader: the core signatures declare about fifty.
      def global_declarations
        @state[:global_declarations] ||= build_global_declarations
      end
      private :global_declarations

      def build_global_declarations
        environment = env
        return {}.freeze if environment.nil?

        table = environment.global_decls.each_with_object({}) do |(name, entry), acc|
          type = Inference::RbsTypeTranslator.translate(entry.decl.type)
          next if type.is_a?(Type::Bot)

          path = self.class.declaration_buffer_name(entry.decl)
          acc[name.to_sym] = [type, !path.nil? && core_stdlib_roots.any? { |root| path.start_with?(root) }].freeze
        end
        table.freeze
      rescue ::RBS::BaseError
        {}.freeze
      end
      private :build_global_declarations

      # The total RBS-environment build failure captured this run, or nil when the env built. Unlike
      # {#quarantined_signatures} — which the env survives, one file lighter, and which is re-derived so a
      # cache HIT reports it too — a total failure collapses the WHOLE env to nil. Project-vs-bundled
      # `RBS::DuplicatedDeclarationError`s are quarantined per-file since #777; this slot remains for
      # unrecoverable build errors (e.g. bundled-vs-bundled collisions, or hosts without a transactional
      # `sources`/`unload` API). A failed build produces no cached success to hide behind (nothing is
      # persisted, so every run re-attempts and re-raises), so this is captured directly in {#env}'s rescue
      # rather than re-derived. Forcing `env` (any query does) populates it.
      #
      # @return `[error_class_name, first_error_line,
      #   conflicting_buffer_names]`, or nil when the environment built successfully.
      def env_build_failure
        env unless @state[:env_loaded]
        @state[:env_build_failure]
      end

      # Issue #2517 — builds the environment now when a core is selected, so a core it does not build from raises
      # its {CoreRootError} at the caller rather than at the first query inside analysis. No-op for the default core.
      def verify_core_root!
        env if @core_root
        nil
      end

      # Issue #2883 — builds the environment now, for the default core as {#verify_core_root!} does for a selected one,
      # so no `type_of` builds it lazily (ADR-129 G1': the core-root Frame the build reads is never read inside typing).
      def prepare_for_typing!
        env
        nil
      end

      # Issue #696 — the PER-CLASS sibling of {#env_build_failure}, one tier quieter in consequence: an
      # `RBS::DefinitionBuilder` failure ({#build_instance_definition} / {#build_singleton_definition}'s
      # rescue) leaves the class KNOWN but with no method surface, so every call on it — real methods and
      # typos alike — reads `Dynamic[top]` and stops being checkable. `class_known?` consults
      # {#known_class_names_set}, never a definition build, so nothing downstream can tell the difference.
      #
      # NOT forced the way {#env_build_failure} forces `env`, and it MUST NOT be: definition builds are lazy
      # (ADR-54 WD1 — per class, on first demand), so this answers "which classes has THIS loader failed to
      # build so far". A reader that forces would have to build every known class, which is a different and
      # far more expensive question than the run asked. The consequence for callers is a timing contract: a
      # snapshot taken before the per-file loop reads empty. `Runner::PoolCoordinator` reads it after.
      #
      # Recorded, not derived. The two conditions this sits beside are re-derivable from the built env
      # ({#quarantined_signatures} re-parses; {#virtual_rbs_collision_quarantined} inspects buffers), but a
      # definition-build failure leaves no trace in the env at all — the env is fine; it is the BUILD over it
      # that raised — so the rescue is the only place that ever knows.
      #
      # @return `[class_name, error_class_name, member, conflicting_buffer_names,
      #   unresolved_type_name_detail]`, one per class, in first-failure order (issue #997 added the fifth
      #   slot; see {#unresolved_type_name_detail} — `nil` there for every failure kind but an unresolvable
      #   type name). Empty for a healthy sig set, which is the common case.
      def definition_build_failures
        (@state[:definition_build_failures] || []).dup.freeze
      end

      # Issue #1929 — re-ask for `class_name`'s definition on behalf of a PREVIOUS run's analysis, which
      # demanded it and found it failing. An `--incremental` recheck replays that run's failures, and one
      # whose conflicting buffer is a file the recheck re-synthesized cannot be replayed as it stands (the
      # edit may have fixed it), while the file that demanded the class may sit outside the recheck's
      # closure and never ask again. Re-asking here re-derives the answer over the current signatures: a
      # class that still fails is reported with its current tuple, one that now builds is not.
      #
      # A real demand, not {#during_internal_demand}: it stands in for the analysis's own, which is what
      # #696 binds the reported set to. Both sides are asked, since the replayed tuple does not record which
      # side the analysis demanded ({#report_definition_build_failure} builds both anyway).
      #
      # @return the class's current tuple, or nil when it now builds.
      def redemand_definition(class_name)
        key = class_name.to_s.delete_prefix("::")
        instance_definition(key)
        singleton_definition(key)
        definition_build_failures.find { |failure| failure.first == key }
      end

      # Issue #3811 — every virtual (inline-synthesized) contribution the run dropped, as `[name, reason, detail]`
      # triples ({InlineRbsDrops.derive}): one whose text does not parse, and one that parses but is absent from
      # the built env because it collides with another source. Derived from the env and the loader's inputs
      # rather than recorded during build — the {#quarantined_signatures} trick — so a cache HIT, which never runs
      # the build, reports the same drops: the marshalled env simply lacks the dropped buffers.
      def virtual_rbs_dropped
        @state[:virtual_rbs_dropped] ||= begin
          built = @state[:env]
          InlineRbsDrops.derive(built, @virtual_rbs, builder: built && builder)
        end
      end

      # The drops a run REPORTS ({InlineRbsDrops.reportable}): every unparseable source, and each collision that lost a
      # declaration. A collision that lost nothing is still a drop ({#virtual_rbs_dropped}), but it is not news.
      def virtual_rbs_reported
        @state[:virtual_rbs_reported] ||= InlineRbsDrops.reportable(virtual_rbs_dropped)
      end

      # The collision drops only ({#virtual_rbs_dropped}): buffer names absent from the built env whose text parses.
      # An unparseable buffer is {#virtual_rbs_dropped}'s, not a collision.
      #
      # @return virtual buffer names (source-file paths) whose contribution was dropped for a collision.
      def virtual_rbs_collision_quarantined
        virtual_rbs_dropped.filter_map { |name, reason, _detail| name if reason == InlineRbsDrops::COLLISION }
      end

      # Issue #1075 / ADR-112 WD5 — one {MemberConsistency::Record} per `(class, method, kind)` the project's
      # own `signature_paths:` and an inline (rbs-inline) source both declare, saying which side bound and
      # why, plus one per `rigor:v1:return:` / `rigor:v1:param:` refinement that exceeds its member's own
      # declared type. The rest of the file's annotations still bind either way, and the class keeps its
      # method surface instead of failing its definition build.
      #
      # The sibling of {#virtual_rbs_collision_quarantined} one granularity finer: that one names a whole
      # inline FILE dropped for a class-level duplicate, this one names a single member. Both are derived
      # rather than recorded, so a cache HIT — where no build ran — reports the same condition; here the
      # derivation reads the loader's inputs rather than the built env, because a stripped member leaves no
      # trace in the env at all.
      #
      # @return the records, sorted. Empty (and free) whenever the project contributes no inline RBS.
      #
      # @param proof — a {MemberConsistency::RbsProof} over this loader, without which no pair is reported
      #   as a contradiction (only the severity of a row depends on it, never which declaration binds).
      def member_consistency(proof: nil)
        key = proof ? :member_consistency_proven : :member_consistency
        @state[key] ||= self.class.member_consistency_for(
          signature_files - self.class.project_sig_files(@deferred_signature_paths),
          @virtual_rbs, proof: proof
        ).records
      end

      # The referenced-but-undeclared types {.stub_missing_referenced_types} stubbed so the project classes
      # that mention them could build (e.g. an unavailable `DRb::DRbServer`, or a stale
      # `Textbringer::EditorError`). Recovered off the built env like {#synthesized_namespaces}, so it
      # survives the marshalled-env cache.
      #
      # Class / module stubs only — the `interface` and `type` stubs {.stub_declaration_for} also emits live in
      # `interface_decls` / `type_alias_decls`, not `class_decls`. That is deliberate: this list exists to feed
      # {#synthesized_type_names}, whose consumers key on a nominal receiver's class name, and both of those
      # kinds already read as untyped through {Inference::RbsTypeTranslator}.
      def synthesized_stub_types
        names_synthesized_in(SYNTHETIC_STUB_BUFFER)
      end

      # Every type name Rigor invented to make an otherwise-inert / unbuildable project signature set resolve
      # — both the namespace stubs and the referenced-type stubs. {MethodDispatcher} resolves a call whose
      # receiver is one of these (and that no real signature answered) to `Dynamic[Top]`, so the empty stub
      # never mis-fires `call.undefined-method`. Memoised; empty (and cheap) for the common well-formed sig
      # set.
      def synthesized_type_names
        @state[:synthesized_type_names] ||= (synthesized_namespaces + synthesized_stub_types + opaque_types).to_set
      end

      # ADR-141 WD3 — the classes and modules every declaration of which is `%a{rigor:v1:opaque}`: the built-in
      # inline-RBS reader declares a name it cannot state more of that way, so an annotation that names it resolves.
      # They read like a stub. A name another declaration (a `sig/` file) states is not one.
      def opaque_types
        e = env unless @virtual_rbs.nil? || @virtual_rbs.empty?
        return [] if e.nil?

        e.class_decls.filter_map do |type_name, entry|
          decls = self.class.entry_declarations(entry)
          type_name.to_s.delete_prefix("::") if !decls.empty? && decls.all? { |decl| RbsExtended.opaque?(decl) }
        end
      end

      # Returns true when an RBS class or module declaration with the given name is loaded. Accepts
      # unprefixed or top-level-prefixed names ("Integer" or "::Integer"). Memoized per-name (positive and
      # negative results both cache).
      #
      # When `cache_store` is set, the loader fetches the entire set of known class / module / alias names
      # once (per process) through {Cache::RbsKnownClassNames.fetch} and answers `class_known?` from the
      # in-memory Set. Cold runs pay a single env walk and persist the result; warm runs (and a separate
      # loader sharing the same Store) skip the env walk entirely.
      def class_known?(name)
        key = name.to_s
        return @class_known_cache[key] if @class_known_cache.key?(key)

        @class_known_cache[key] = if cache_store
                                    cached_class_known(name)
                                  else
                                    compute_class_known(name)
                                  end
      end

      # Returns true when the named RBS declaration is a Module (`RBS::AST::Declarations::Module`) rather
      # than a Class. The user-class fallback tier (`UserClassFallback`) consults this to route
      # `Nominal[M].some_kernel_method` (where M is a module mixin like `PP::ObjectMixin`) through the
      # `Nominal[Object]` fallback, because every concrete includer of M sees Kernel / Object instance
      # methods as part of its own ancestor chain.
      #
      # Returns false for classes, for unknown names, and when the RBS environment failed to build
      # (fail-soft).
      def rbs_module?(name)
        return false if env.nil?

        rbs_name = parse_type_name(name)
        return false if rbs_name.nil?

        entry = env.class_decls[rbs_name]
        entry.is_a?(::RBS::Environment::ModuleEntry)
      rescue ::RBS::BaseError
        false
      end

      # ADR-140 (#3790) — the classes the RBS environment declares below `class_name`, transitively, or nil when
      # there are more than `limit` of them or no environment ({RbsDescendants}). Memoised per loader.
      def descendants_within(class_name, limit)
        return nil if env.nil?

        children = (@state[:declared_children] ||= RbsDescendants.children(env, self.class))
        RbsDescendants.within(children, class_name.to_s.delete_prefix("::"), limit)
      end

      # Issue #1698 — the modules and classes `name`'s RBS declarations place in its ancestry, read from the
      # declarations themselves rather than through the definition builder, so a declaration whose definition
      # fails to build (a missing mixin, a superclass mismatch) still yields what it declares: each declaration's
      # `include` / `prepend` members and a class's superclass, followed through the other RBS-declared modules
      # and classes they name, `::`-stripped and without `name` itself. `[names, complete]`: `complete` is false
      # when a name on the way is not an RBS class or module (an alias, an undeclared mixin), when the walk
      # passes 64 names, or when the environment is unavailable; `names` is then what was read so far. Interface
      # includes own no constants and are skipped. Memoised per loader.
      def declared_ancestry(name)
        memo = (@state[:declared_ancestry] ||= {})
        key = name.to_s.delete_prefix("::")
        memo[key] ||= build_declared_ancestry(key).freeze
      end

      def build_declared_ancestry(key)
        environment = env
        return [[].freeze, false] if environment.nil?

        names = []
        complete = true
        pending = [key]
        until pending.empty?
          current = pending.shift
          entry = environment.class_decls[parse_type_name(current)]
          if entry.nil?
            complete = false
            next
          end
          declared_parents(entry).each do |parent|
            next if parent == key || names.include?(parent)

            names << parent
            pending << parent
          end
          next unless names.size > 64

          complete = false
          break
        end
        [names.freeze, complete]
      rescue ::RBS::BaseError
        [[].freeze, false]
      end
      private :build_declared_ancestry

      def declared_parents(entry)
        self.class.entry_declarations(entry).flat_map do |decl|
          parents = decl.respond_to?(:members) ? decl.members.filter_map { |member| mixin_parent(member) } : []
          superclass = decl.respond_to?(:super_class) ? decl.super_class : nil
          parents << superclass.name.to_s.delete_prefix("::") if superclass
          parents
        end
      end
      private :declared_parents

      def mixin_parent(member)
        return nil unless member.is_a?(::RBS::AST::Members::Include) || member.is_a?(::RBS::AST::Members::Prepend)
        return nil if member.name.interface?

        member.name.to_s.delete_prefix("::")
      end
      private :mixin_parent

      # Issue #2681 — every method name declared, on either side, by `name`'s RBS declarations and by the classes and
      # modules they inherit, include, prepend or extend, `::`-stripped names in `skip` excepted. Read from the
      # declarations as {#declared_ancestry} reads them, not through the definition builder: a definition that fails to
      # build reports a coverage diagnostic each time it is asked for. A superset of what the built definitions hold
      # is harmless to the one reader, a gate in front of ADR-43's override walk. Empty when the environment is
      # unavailable; the walk stops at 64 owners.
      def declared_method_names(name, skip: [])
        return Set.new if env.nil?

        names = Set.new
        pending = [name.to_s.delete_prefix("::")]
        seen = Set.new
        until pending.empty? || seen.size > 64
          owner = pending.shift
          next if seen.include?(owner) || skip.include?(owner)

          seen << owner
          entry = env.class_decls[parse_type_name(owner)]
          self.class.entry_declarations(entry).each { |decl| read_declared_methods(decl, names, pending) } if entry
        end
        names
      rescue ::RBS::BaseError
        Set.new
      end

      def read_declared_methods(decl, names, pending)
        superclass = decl.respond_to?(:super_class) ? decl.super_class : nil
        pending << superclass.name.to_s.delete_prefix("::") if superclass
        return unless decl.respond_to?(:members)

        decl.members.each do |member|
          case member
          when ::RBS::AST::Members::MethodDefinition, ::RBS::AST::Members::AttrReader
            names << member.name
          when ::RBS::AST::Members::AttrAccessor, ::RBS::AST::Members::AttrWriter
            names << member.name << :"#{member.name}="
          when ::RBS::AST::Members::Alias
            names << member.new_name
          when ::RBS::AST::Members::Include, ::RBS::AST::Members::Prepend, ::RBS::AST::Members::Extend
            pending << member.name.to_s.delete_prefix("::") unless member.name.interface?
          end
        end
      end
      private :read_declared_methods

      # Issue #2321 — every class name an RBS class declaration names as its superclass, `::`-stripped: a class
      # absent from the set has no RBS-declared subclass. `nil` when the environment is unavailable or fails to read,
      # so a caller cannot mistake an unread environment for one without subclasses. Memoised per loader.
      def superclass_names
        return @state[:superclass_names] if @state.key?(:superclass_names)

        @state[:superclass_names] = build_superclass_names&.freeze
      end

      def build_superclass_names
        return nil if env.nil?

        names = Set.new

        env.class_decls.each_value do |entry|
          self.class.entry_declarations(entry).each do |decl|
            superclass = decl.respond_to?(:super_class) ? decl.super_class : nil
            names << superclass.name.to_s.delete_prefix("::") if superclass
          end
        end
        names
      rescue ::RBS::BaseError
        nil
      end
      private :build_superclass_names

      # Yields every known class / module / alias name (top-level prefixed) currently loaded into the
      # environment. The cache producer that materialises the known-name set uses this so it never recurses
      # back through {#class_known?}.
      def each_known_class_name
        return enum_for(:each_known_class_name) unless block_given?
        return if env.nil?

        env.class_decls.each_key { |rbs_name| yield rbs_name.to_s }
        env.class_alias_decls.each_key { |rbs_name| yield rbs_name.to_s }
      rescue ::RBS::BaseError
        # fail-soft: a broken RBS environment yields no names. Analyzer-internal errors (NameError,
        # NoMethodError, LoadError) are NOT swallowed — those are bugs and must surface so they don't hide
        # silently the way the v0.0.9 cache `Cache::Descriptor` regression did.
      end

      # Yields every type-alias declaration loaded into the environment (`type foo = ...`).
      # Yields `[type_name, decl_entry]` pairs.
      def each_type_alias_decl
        return enum_for(:each_type_alias_decl) unless block_given?
        return unless env

        env.type_alias_decls.each do |type_name, decl_entry|
          yield [type_name, decl_entry]
        end
      end

      # ADR-20 slice 2e — iterates over every `%a{...}` annotation attached to a class- or module-level
      # declaration in the loaded RBS environment, yielding `(annotation_string, source_location)` pairs.
      #
      # Declarations come from {.entry_declarations}, NOT from a direct `entry.each_decl`: that accessor is
      # RBS 4.x-only, so the direct call raised `NoMethodError` on every RBS 3.x host — inside a rescue that
      # deliberately does not swallow `NoMethodError`. It stayed latent because nothing the `rbs-compat` job
      # runs reached an annotated declaration until #672 added a spec under `spec/rigor/environment` that
      # drives a whole `Runner`.
      # Used by {Rigor::Inference::HktRegistry.scan_rbs_loader} to find `rigor:v1:hkt_register` /
      # `rigor:v1:hkt_define` directives in user-authored overlays and merge them into the per-`Environment`
      # HKT registry. Yields nothing when the env failed to build (fail-soft, same shape as
      # {#each_known_class_name}).
      def each_class_decl_annotation
        return enum_for(:each_class_decl_annotation) unless block_given?
        return if env.nil?

        env.class_decls.each_value do |entry|
          self.class.entry_declarations(entry).each do |decl|
            next unless decl.respond_to?(:annotations)

            decl.annotations.each { |a| yield a.string, a.location }
          end
        end
      rescue ::RBS::BaseError, ::Ractor::IsolationError
        # fail-soft: matches each_known_class_name's policy. Ractor::IsolationError surfaces when the scan
        # is invoked from a non-main Ractor pool worker before ADR-15's full deep-freeze migration completes
        # — the worker falls back to the base (builtins-only) registry rather than crashing.
      end

      # Like {#each_class_decl_annotation}, but also yields the owning class / module's RBS name as the
      # first block argument: `(class_name, annotation_string, location)`. Used by
      # {Rigor::RbsExtended::ConformanceChecker} to resolve a `rigor:v1:conforms-to` directive back to the
      # class it annotates. Same fail-soft policy as the un-named variant.
      def each_class_decl_annotation_with_name
        return enum_for(:each_class_decl_annotation_with_name) unless block_given?
        return if env.nil?

        env.class_decls.each do |rbs_name, entry|
          self.class.entry_declarations(entry).each do |decl|
            next unless decl.respond_to?(:annotations)

            decl.annotations.each { |a| yield rbs_name.to_s, a.string, a.location }
          end
        end
      rescue ::RBS::BaseError, ::Ractor::IsolationError
        # fail-soft: see #each_class_decl_annotation.
      end

      # Returns a frozen mapping from each loaded class / module name (top-level prefixed)
      # to the file path of its FIRST declaration's RBS source. Used by {Rigor::Analysis::RunStats} to
      # attribute the type universe between "project sig/" (paths under the configured `signature_paths`)
      # and "bundled" (everything else — RBS core, stdlib libraries, gem-bundled RBS). Each value is a frozen
      # `String` so the whole result is `Ractor.shareable?` — the Phase 4b worker pool ships a snapshot back
      # to the coordinator on the first `:prepare` message.
      def class_decl_paths
        return {}.freeze if env.nil?

        result = {}
        env.class_decls.each do |rbs_name, entry|
          decl = self.class.primary_decl_for(entry)
          next if decl.nil?

          location = decl.location
          next if location.nil?

          buffer = location.buffer
          name = buffer.respond_to?(:name) ? buffer.name : nil
          next if name.nil?

          result[rbs_name.to_s.dup.freeze] = name.to_s.dup.freeze
        end
        result.freeze
      rescue ::RBS::BaseError
        {}.freeze
      end

      # @return the resolved instance definition for `class_name`, or nil when the
      #   class is unknown or its definition cannot be built (RBS may raise on broken hierarchies; we
      #   fail-soft and return nil so the caller can fall back).
      #
      # Built on demand from the (possibly cache-loaded) env; the in-memory `@instance_definition_cache`
      # keeps the per-process short-circuit. ADR-54 WD1 retired the definitions disk blob: given a cached
      # env, `Marshal.load`-ing every definition was measurably slower (and allocation-heavier) than
      # rebuilding the ones a run actually touches.
      #
      # Issue #696 — the report fires HERE, on the result, rather than in `build_*`'s rescue, and it fires on
      # a memo hit too. `#prewarm`'s cached producers walk every known class through this method, so by the
      # time a run demands `String` the nil is already memoised and the rescue will never run again; a report
      # wired to the rescue would say nothing. The guard keeps the cost on the hot path at one `@state` read,
      # and only on the nil branch — `nil` here is overwhelmingly an unknown class, not a failed build.
      def instance_definition(class_name)
        key = class_name.to_s
        definition =
          if @instance_definition_cache.key?(key)
            @instance_definition_cache[key]
          else
            @instance_definition_cache[key] = build_instance_definition(class_name)
          end
        report_definition_build_failure(class_name) if definition.nil? && @state[:definition_build_details]
        definition
      end

      def instance_method(class_name:, method_name:)
        definition = instance_definition(class_name)
        return nil unless definition

        ancestor_capture.repair(definition.methods[method_name.to_sym], class_name)
      end

      # @return every instance-method name on `class_name` — own, inherited, and
      #   included — as resolved by `RBS::DefinitionBuilder`. Returns `nil` (NOT `[]`) when the class
      #   definition cannot be built so callers can tell "no methods" apart from "unknown class". Used by the
      #   `rigor:v1:conforms-to` presence check ({Rigor::RbsExtended::ConformanceChecker}).
      def instance_method_names(class_name)
        definition = instance_definition(class_name)
        return nil unless definition

        definition.methods.keys
      end

      # @return the built definition for the RBS interface `interface_name`
      #   (`_RewindableStream`), whose `.methods` are the required members (including interface-ancestor
      #   members). Returns `nil` when the name does not resolve to a loaded interface (a typo, or the
      #   defining library / sig set is not on the load path). Fail-soft on RBS build errors.
      def interface_definition(interface_name)
        rbs_name = parse_type_name(interface_name)
        return nil unless rbs_name
        return nil if env.nil?
        return nil unless env.interface_decls.key?(rbs_name)

        builder.build_interface(rbs_name)
      rescue ::RBS::BaseError
        nil
      end

      # An interface member of {#interface_definition}, with a captured type variable undone ({AncestorCapture}).
      def interface_method(interface_name, method_name)
        ancestor_capture.repair_interface(interface_definition(interface_name)&.methods&.[](method_name.to_sym))
      end

      # @return every method name required by the RBS interface `interface_name`, or nil
      #   when it does not resolve. Thin accessor over {#interface_definition} for the presence check.
      def interface_method_names(interface_name)
        interface_definition(interface_name)&.methods&.keys
      end

      # @param rbs_alias — a type-alias reference (`string`, `int`, `range[int?]`, …)
      #   appearing in a method signature.
      # @return the alias's aliased type one level out, with type arguments substituted
      #   for a generic alias (`string` → `::String | ::_ToStr`; `range[int?]` → `::Range[int?] |
      #   ::_Range[int?]`), or nil for an unresolved name. Lets a caller see through the alias that
      #   {Inference::RbsTypeTranslator} otherwise degrades to `untyped`, which is why an interface/alias
      #   parameter does not reject `nil`. `expand_alias2` handles the (rarer) generic case — a `range[T]`
      #   param previously fell back to "admits", which suppressed e.g. `MatchData#[](nil)`.
      def expand_type_alias(rbs_alias)
        return nil if env.nil?

        name = rbs_alias.name
        name = name.absolute! unless name.absolute?
        return nil unless env.type_alias_decls.key?(name)

        # Memoized per (name, args): the env is immutable for the loader's lifetime, so the expansion is a
        # pure function of the pair, and #529's translator wiring re-expands the same handful of aliases
        # (`Prism::node`, `int`, `string`, …) at every call site — the memo recoups most of that wall cost.
        memo = (@state[:type_alias_expansions] ||= {})
        key = [name, rbs_alias.args]
        return memo[key] if memo.key?(key)

        memo[key] = builder.expand_alias2(name, rbs_alias.args)
      rescue ::RBS::BaseError, StandardError
        nil
      end

      # #775 — the memo {Inference::RbsTypeTranslator} keeps, per loader, for the translated form of a closed alias
      # expansion (keyed by the expansion). It lives here because the translation reads this loader's environment
      # through any alias nested in the expansion ({#expand_type_alias}): another loader's `b` may differ under an
      # equal `a`, and the entry goes with the loader. The translator is its only reader and writer.
      def closed_alias_translations
        @state[:closed_alias_translations] ||= {}
      end

      # An independent resolver for a read-only consumer. Its memo belongs to the caller, never the loader cache.
      def type_name_resolver
        environment = env
        return nil if environment.nil?

        klass = ::RBS::Resolver::TypeNameResolver
        if klass.respond_to?(:build)
          klass.build(environment)
        else
          # Older RBS 3.x takes the environment instead of the current constructor's name tables.
          klass.new(environment) # rigor:disable call.wrong-arity
        end
      end

      # Issue #3795 — what {RbsExtended::PayloadNames} reads, built on first use: the env, its type-name resolver (a
      # build walks every declared name) and the per-annotation memo. The env is immutable for the loader's lifetime.
      def payload_names_state
        @state[:payload_names] ||= { env: env, resolver: type_name_resolver, memo: {}.compare_by_identity }
      end

      # The resolved alias declaration, without substituting type arguments or translating its AST.
      def type_alias_declaration(name)
        declarations = env&.type_alias_decls
        declarations&.[](name)&.decl
      end

      # @return the resolved singleton (class object) definition for `class_name`. The
      #   methods on this definition are the *class methods* of `class_name`, including those inherited from
      #   `Class` and `Module` for class types. Returns nil for unknown names and on RBS build errors
      #   (fail-soft).
      #
      # Built on demand from the env with a per-process memo; the same on-demand discipline as
      # {#instance_definition} (ADR-54 WD1).
      #
      # The singleton twin of {#instance_definition}, reporting on the same terms (issue #696).
      def singleton_definition(class_name)
        key = class_name.to_s
        definition =
          if @singleton_definition_cache.key?(key)
            @singleton_definition_cache[key]
          else
            @singleton_definition_cache[key] = build_singleton_definition(class_name)
          end
        report_definition_build_failure(class_name) if definition.nil? && @state[:definition_build_details]
        definition
      end

      # Issue #915 — the MODULE names in `class_name`'s singleton ancestry, as RBS declares it. A
      # `class C; extend M; end` written in a project's own `sig/` puts `M` there and nothing else in the
      # environment surface exposes it: {#ancestor_names_for} answers the instance side only.
      #
      # Modules only, deliberately. `RBS::DefinitionBuilder#build_singleton` mixes the extended modules in
      # with the singleton's class chain (`Class`, `Module`, `Object`, `BasicObject`), and the classes there
      # are already what the `Class` approximation in `Inference::Narrowing` reasons through. The modules
      # that survive the filter — the declared `extend` targets, plus `Kernel` through `Object` — are each a
      # true answer to `C.is_a?(M)`.
      #
      # Marked as an internal demand for the same reason {#ancestor_names_for} is (issue #696): asking
      # whether a module sits in an ancestry is not asking whether the class's method surface resolves, and
      # letting it report would make the reported class list depend on the cache state.
      #
      # @return `::`-stripped module names, or `[]` for an unknown class and on any RBS build error.
      def singleton_extended_module_names(class_name)
        key = class_name.to_s.delete_prefix("::")
        during_internal_demand do
          definition = singleton_definition(key)
          next [].freeze if definition.nil?

          definition.ancestors.ancestors.filter_map do |ancestor|
            name = ancestor.name.to_s.delete_prefix("::")
            name if ancestor.is_a?(::RBS::Definition::Ancestor::Instance) && rbs_module?(name)
          end.uniq.freeze
        end
      rescue ::RBS::BaseError, StandardError
        [].freeze
      end

      # Issue #1752 — the lookup of `class_name`'s class object as RBS declares it, the singleton twin of
      # {#ancestor_names_for}: `[:singleton, name]` for each singleton class on it (`C`'s, then each superclass's)
      # and `[:instance, name]` for each module or class whose instance methods it reaches (the declared `extend`s,
      # then `Class`, `Module`, `Object`, `Kernel` and `BasicObject` for a class, `Module` onwards for a module), in
      # lookup order. A refinement of `Object` or `Module` answers a call on a class object through the second kind.
      #
      # Marked as an internal demand, as {#ancestor_names_for} is (issue #696). Memoised per name: the environment is
      # immutable for the loader's lifetime.
      #
      # @return `::`-stripped pairs, or `[]` for an unknown class and on any RBS build error.
      def singleton_ancestors_for(class_name)
        key = class_name.to_s.delete_prefix("::")
        memo = (@state[:singleton_ancestors] ||= {})
        return memo[key] if memo.key?(key)

        memo[key] = build_singleton_ancestors(key)
      end

      def build_singleton_ancestors(key)
        during_internal_demand do
          definition = singleton_definition(key)
          next [].freeze if definition.nil?

          definition.ancestors.ancestors.map do |ancestor|
            kind = ancestor.is_a?(::RBS::Definition::Ancestor::Singleton) ? :singleton : :instance
            [kind, ancestor.name.to_s.delete_prefix("::")].freeze
          end.uniq.freeze
        end
      rescue ::RBS::BaseError, StandardError
        [].freeze
      end
      private :build_singleton_ancestors

      # @return the class method on `class_name`. For example,
      #   `singleton_method(class_name: "Integer", method_name: :sqrt)` returns the definition for
      #   `Integer.sqrt`, while `singleton_method(class_name: "Foo", method_name: :new)` returns Class#new
      #   for any class type.
      def singleton_method(class_name:, method_name:)
        definition = singleton_definition(class_name)
        return nil unless definition

        definition.methods[method_name.to_sym]
      end

      # Slice 4 phase 2d. Returns the class's declared type-parameter names as Symbols (e.g., `[:Elem]` for
      # `Array`, `[:K, :V]` for `Hash`). Used by the dispatcher to build the substitution map from receiver
      # `type_args` into the method's return type. The instance definition is the canonical source because
      # singleton methods (e.g., `Array.new`) parameterize over the same `Elem` as instance methods.
      #
      # Returns an empty array for non-generic classes and for unknown names (the loader stays fail-soft).
      # NOTE: in the `rbs` gem, `RBS::Definition#type_params` returns the names directly, not the AST
      # `TypeParam` object (those live on the AST level).
      #
      # When `cache_store` is set, the loader fetches the entire type-parameter-name table once (per
      # process) through {Cache::RbsClassTypeParamNames.fetch} and answers point lookups from it. Cold runs
      # build the table once and persist it; warm runs (and a separate loader sharing the same Store) skip
      # the env walk entirely.
      #
      # #775 — memoised per class name and answered as a frozen list. `RBS::Definition#type_params` is not
      # an accessor: it re-derives the names through the entry's type-param declarations (a substitution
      # per call), and generic dispatch asks for the receiver class's names on every call (~110k times on
      # the lib self-check, the largest remaining rbs-side allocation). The env is immutable for the
      # loader's lifetime, so the answer never changes; every consumer only reads it.
      def class_type_param_names(class_name)
        memo = (@state[:type_param_names] ||= {})
        key = class_name.to_s
        return memo[key] if memo.key?(key)

        memo[key] =
          if cache_store
            type_param_names_table.fetch(key.delete_prefix("::"), NO_TYPE_PARAMS).freeze
          else
            definition = instance_definition(class_name)
            definition ? definition.type_params.freeze : NO_TYPE_PARAMS
          end
      end

      NO_TYPE_PARAMS = [].freeze
      private_constant :NO_TYPE_PARAMS

      # Issue #2436 — the `RBS::AST::TypeParam` list a loaded declaration of `class_name` spells (`[unchecked out
      # E]` for `Array`), read off the declarations rather than through {#class_type_param_names}: a definition
      # build validates the entry and raises on one whose declarations already disagree, which is the env sig-gen
      # is asked to repair. The first declaration answers, as it is the one rbs compares every other against
      # ({.generic_arity_conflict}). Empty for a non-generic or unknown name, and when the environment did not
      # build.
      def class_declaration_type_params(class_name)
        memo = (@state[:declaration_type_params] ||= {})
        key = class_name.to_s.delete_prefix("::")
        memo.fetch(key) { memo[key] = read_declaration_type_params(key) }
      end

      def read_declaration_type_params(key)
        rbs_name = parse_type_name(key)
        entry = rbs_name && env&.class_decls&.[](rbs_name)
        return NO_TYPE_PARAMS if entry.nil?

        first = self.class.entry_declarations(entry).first
        params = first.respond_to?(:type_params) ? first.type_params : nil
        params.nil? || params.empty? ? NO_TYPE_PARAMS : params.dup.freeze
      rescue ::RBS::BaseError
        NO_TYPE_PARAMS
      end
      private :read_declaration_type_params

      def class_ordering(lhs, rhs)
        @hierarchy.class_ordering(lhs, rhs)
      end

      # The ancestor chain of ONE class, as {RbsHierarchy} asks it to order two classes.
      #
      # Issue #696 review (second pass) — this used to live in the hierarchy, which branched on
      # `cache_store`: with a store it built the whole `RbsClassAncestorTable` and read one key, without a
      # store it demanded that one class. Three configurations, three different answers to "which classes
      # failed to build" for one project — 504 classes on a cold store, 0 on a warm one, 2 with no store —
      # and on the DEFAULT `--workers=0` path, where nothing pre-warms the store first, the cold answer was
      # the one written into the run-result cache and replayed on every warm run after it.
      #
      # The fix is {#during_internal_demand} on BOTH sides, not the removal of the branch. Collapsing to a
      # per-class demand everywhere was tried first and measured 50x slower on the warm path a cached run
      # actually takes (200 orderings: 0.0035s reading the table, 0.18s building 400 definitions), which is
      # the wrong trade for a determinism the marking already buys. What has to be identical across cache
      # states is the diagnostic, and with both sides marked neither contributes to it: the reported set is
      # the classes whose METHOD SURFACE the analysis demanded, in every configuration. The memo-hit report
      # in {#instance_definition} is what makes that hold — a class this path built and memoised as nil is
      # still reported when a real demand for it arrives later.
      #
      # The table side goes through {#ancestor_names_table}, the loader's own marked accessor, rather than
      # `Cache::RbsClassAncestorTable.fetch` directly. That direct fetch was the bypass: it walked every
      # known class through the public {#instance_definition} with nothing marking it.
      #
      # Answers are identical on both sides — the table's producer computes exactly this, keyed the same
      # way, and both yield `[]` for an unknown or unbuildable class. Pinned by spec across all three cache
      # states.
      #
      # @return `::`-stripped ancestor names, or `[]` for an unknown or unbuildable class.
      def ancestor_names_for(class_name)
        key = class_name.to_s.delete_prefix("::")
        during_internal_demand do
          next ancestor_names_table.fetch(key, [].freeze) if cache_store

          definition = instance_definition(key)
          next [].freeze if definition.nil?

          definition.ancestors.ancestors.map { |ancestor| ancestor.name.to_s.delete_prefix("::") }.uniq.freeze
        end
      rescue ::RBS::BaseError, StandardError
        [].freeze
      end

      # @return every RBS-declared constant name (top-level prefixed, e.g., `"::Math::PI"`)
      #   currently loaded into the environment. Used by the cache producer that materialises the
      #   constant-type table; ordinary callers should keep using {#constant_type} for point lookups.
      def constant_names
        return [] if env.nil?

        env.constant_decls.keys.map(&:to_s)
      rescue ::RBS::BaseError
        []
      end

      # Yields `(name, entry)` for every RBS constant declaration currently loaded into the environment. The
      # cache producer uses this to materialise the constant-type table without going back through
      # {#constant_type} (which would recurse back into the cache when `cache_store` is set).
      def each_constant_decl
        return enum_for(:each_constant_decl) unless block_given?
        return if env.nil?

        env.constant_decls.each do |rbs_name, entry|
          yield rbs_name.to_s, entry
        end
      rescue ::RBS::BaseError
        # fail-soft: a broken RBS environment yields no entries.
      end

      # ADR-113 — the RBS declaration of the constant `name` (qualified) as `[type, buffer name]`, or nil when no
      # signature declares it. `rigor lens` reports the declared type with the provenance the buffer names.
      def constant_declaration(name)
        rbs_name = parse_type_name(name)
        entry = rbs_name && env&.constant_decls&.[](rbs_name)
        return nil unless entry

        [entry.decl.type.to_s, entry.decl.location&.buffer&.name.to_s]
      rescue ::RBS::BaseError
        nil
      end

      # Slice A constant-value lookup. Returns the translated `Rigor::Type` for a non-class constant
      # declaration (`BUCKETS: Array[Symbol]`, `DEFAULT_PATH: String`, ...) or `nil` when no constant entry
      # exists for `name` in the loaded RBS environment. Callers MUST treat the return value as authoritative
      # when present and as "unknown" when nil; the loader does NOT consult the class declarations here —
      # class objects are still resolved through {#class_known?} and `Environment#singleton_for_name`.
      #
      # When `cache_store` is set, the loader fetches the entire translated constant table once (per
      # process) through {Cache::RbsConstantTable.fetch} and answers point lookups from it. Cold runs pay
      # the translation cost up-front and write the result to disk; warm runs skip the translation entirely
      # and pay only a `Marshal.load` of the table.
      def constant_type(name)
        rbs_name = parse_type_name(name)
        return nil unless rbs_name

        if cache_store
          constant_type_table[rbs_name.to_s]
        else
          translate_constant_decl(rbs_name)
        end
      rescue ::RBS::BaseError
        nil
      end

      # ADR-15 Phase 4b.x — eagerly drives every cached producer (plus the eager definitions tables, computed
      # from the cached env since ADR-54 WD1) so a subsequent worker Ractor can serve all of its RBS queries
      # without ever calling `RBS::EnvironmentLoader.new`. The loader path that calls
      # `EnvironmentLoader.new` transitively reads a chain of non-`Ractor.shareable?` module constants
      # (`RBS::EnvironmentLoader::DEFAULT_CORE_ROOT`, `RBS::Repository::DEFAULT_STDLIB_ROOT`,
      # `Gem::Requirement::DefaultRequirement`, …) and trips `Ractor::IsolationError`. Pre-warming on the
      # main Ractor — env blob loaded, derived tables built — keeps workers off that chain
      # (`RBS::DefinitionBuilder` over an already-built env does not touch it).
      #
      # No-op when `cache_store` is nil — without a Store the worker has no choice but to build env via the
      # loader, so the caller MUST ensure pool mode runs with caching enabled. Returns `self` so the call
      # chains cleanly from the `Runner` pre-spawn hook.
      #
      # Issue #696 — the whole body is a {#during_internal_demand}, not only the producers that happen to walk
      # definitions today. On a COLD store `RbsClassTypeParamNames.compute` and `RbsClassAncestorTable.compute`
      # ask {#instance_definition} for every known class; marking each producer covers that, and marking
      # `#prewarm` itself covers whichever producer grows the same appetite next.
      def prewarm
        return self if cache_store.nil?

        during_internal_demand do
          env
          known_class_names_set
          constant_type_table
          type_param_names_table
          ancestor_names_table
          instance_definitions_table
          singleton_definitions_table
        end
        self
      end

      # ADR-54 WD4 — the shared cache descriptor for every RBS-derived producer consulting this loader.
      # Building it digests every `.rbs` file under `signature_paths` + the vendored gem sigs, and the
      # result is identical across producers, so one build is memoised per loader (on `@state`, alongside
      # `:env` — the env itself is loader-lifetime-memoised, so this adds no new staleness class).
      #
      # Issue #1014 — nil when the engine's source cannot be digested ({Cache::EngineSource::Unavailable});
      # {Cache::RbsCacheProducer.fetch} then computes uncached. Memoised through `key?` rather than `||=` so
      # that answer is reached once: rebuilding it would re-digest the whole signature tree per producer to
      # arrive at the same nil.
      def rbs_cache_descriptor
        return @state[:rbs_cache_descriptor] if @state.key?(:rbs_cache_descriptor)

        require_relative "../cache/rbs_descriptor"
        @state[:rbs_cache_descriptor] =
          begin
            Cache::RbsDescriptor.build(self)
          rescue Cache::EngineSource::Unavailable
            nil
          end
      end

      # ADR-15 Phase 2b — return the loader's read-only query surface as a frozen, `Ractor.shareable?`
      # {Reflection} value object. Built lazily on first access; the loader memoises so repeated calls
      # return the same instance.
      #
      # The Reflection consumes the loader's already-warmed cache producers (or, when no `cache_store` is
      # set, eagerly walks the env). Once constructed, the Reflection carries the derived tables
      # independently and never re-consults the loader — making it safe to share across Ractors while the
      # loader stays per-process / per-Ractor for write-path operations.
      def reflection
        @state[:reflection] ||= begin
          require_relative "reflection"
          Environment::Reflection.new(
            known_class_names: known_class_names_set,
            instance_definitions: instance_definitions_table,
            singleton_definitions: singleton_definitions_table,
            type_param_names: type_param_names_table,
            constant_types: constant_type_table,
            ancestor_names: ancestor_names_table
          )
        end
      end

      # ADR-103 WD6 / #386 — yields `[class name, RBS::AST::Members::MethodDefinition]` for every method
      # member in the built environment that carries at least one annotation.
      #
      # The one reason this walk lives here rather than in its caller: `#env` is private, and it stays
      # private. The effect-envelope reader needs the *annotations* a gem's shipped signatures and
      # Rigor's bundled overlays declare — the accepted stratum of ADR-103 WD6, which discharges a call
      # site's taint because the same trust is already extended to those files' types — and nothing more
      # of the environment. Handing out the environment to get at them would trade a several-MB mutable
      # object for a read the loader can perform itself.
      #
      # Nested declarations are not descended into: `RBS::Environment` already flattens a nested
      # `class Foo::Bar` into its own `class_decls` entry, so a descent would key one member twice.
      #
      # Fail-soft, like every other query here: no environment (a build failure) yields nothing.
      def each_annotated_method_member
        environment = env
        return if environment.nil?

        environment.class_decls.each do |type_name, entry|
          class_name = type_name.to_s.sub(/\A::/, "")
          self.class.entry_declarations(entry).each do |decl|
            members = decl.respond_to?(:members) ? decl.members : nil
            next if members.nil?

            members.each do |member|
              next unless member.is_a?(::RBS::AST::Members::MethodDefinition)
              next if member.annotations.nil? || member.annotations.empty?

              yield class_name, member
            end
          end
        end
      end

      private

      # The `::`-stripped names of every class/module entry whose declarations ALL originated from the given
      # sentinel buffer — i.e. names Rigor synthesized, not names the project declared. Reads off the built
      # env so the answer survives the marshalled env cache; shallowest-first. Empty when the env failed to
      # build.
      def names_synthesized_in(buffer_name)
        e = env
        return [] if e.nil?

        names = e.class_decls.filter_map do |type_name, entry|
          decls = self.class.entry_declarations(entry)
          next if decls.empty?
          next unless decls.all? { |decl| synthetic_decl?(decl, buffer_name) }

          type_name.to_s.sub(/\A::/, "")
        end
        names.sort_by { |name| name.count("::") }
      end

      # True when an AST declaration was emitted into `buffer_name` (one of the synthetic-source sentinels)
      # — identified by the buffer name on its location.
      def synthetic_decl?(decl, buffer_name)
        location = decl.respond_to?(:location) ? decl.location : nil
        location&.buffer&.name.to_s == buffer_name
      end

      def constant_type_table
        @constant_type_table ||= during_internal_demand do
          require_relative "../cache/rbs_constant_table"
          fetch_or_compute_producer(Cache::RbsConstantTable)
        end
      end

      def known_class_names_set
        @known_class_names_set ||= during_internal_demand do
          require_relative "../cache/rbs_known_class_names"
          fetch_or_compute_producer(Cache::RbsKnownClassNames)
        end
      end

      def type_param_names_table
        @type_param_names_table ||= during_internal_demand do
          require_relative "../cache/rbs_class_type_param_names"
          fetch_or_compute_producer(Cache::RbsClassTypeParamNames)
        end
      end

      # ADR-15 Phase 2b — the `Reflection` build path consumes these tables even when `cache_store` is nil
      # (e.g. tests that build a `Reflection` without a persistent cache). The helper routes through the
      # producer's `.fetch` when a store IS available, and falls back to the producer's `.compute`
      # otherwise.
      def fetch_or_compute_producer(producer)
        return producer.fetch(loader: self, store: cache_store) if cache_store

        producer.send(:compute, self)
      end

      # ADR-15 Phase 2b — the normalised ancestor chain of each class. Consumes
      # the existing `RbsClassAncestorTable` producer when `cache_store` is set; falls back to the
      # producer's `compute` otherwise. Used by {#reflection}.
      def ancestor_names_table
        @ancestor_names_table ||= during_internal_demand do
          require_relative "../cache/rbs_class_ancestor_table"
          fetch_or_compute_producer(Cache::RbsClassAncestorTable)
        end
      end

      def cached_class_known(name)
        rbs_name = parse_type_name(name)
        return false unless rbs_name

        known_class_names_set.include?(rbs_name.to_s)
      rescue ::RBS::BaseError
        false
      end

      def translate_constant_decl(rbs_name)
        return nil if env.nil?

        entry = env.constant_decls[rbs_name]
        return nil unless entry

        translated = Inference::RbsTypeTranslator.translate(entry.decl.type)
        translated unless translated.is_a?(Type::Bot)
      end

      # The RBS environment for this loader. Memoised both on success AND on failure: when the env build
      # raises an *unrecoverable* `RBS::BaseError` (project-vs-bundled duplicates are quarantined per-file
      # since #777), retrying on every subsequent `env` call would re-parse and re-resolve the whole sig set
      # per AST node touched during analysis, multiplying per-file analysis cost by ~100x. Failures
      # short-circuit to `nil` here and are surfaced to the user via `warn_about_env_build_failure_once`.
      def env
        raise @state[:core_root_error] if @state[:core_root_error]
        return @state[:env] if @state[:env_loaded]

        @state[:env_loaded] = true
        @state[:env] = cache_store ? cached_env : build_env
        warn_about_quarantined_signatures
        warn_about_virtual_rbs_collisions
        @state[:env]
      rescue ::RBS::BaseError => e
        # Issue #2517 — an environment that does not build from an explicitly selected core is not analysed
        # against at all: the degraded `Dynamic[top]` env would report the very APIs the selection removes as
        # fine. Memoised like the nil env, so every later reader raises the same error instead of rebuilding.
        raise(@state[:core_root_error] = core_root_build_error(e)) if @core_root

        record_env_build_failure(e)
        warn_about_env_build_failure_once(e)
        @state[:env] = nil
      end

      def core_root_build_error(error)
        CoreRootError.new(
          "core_root: #{@core_root.inspect} did not build an RBS environment " \
          "(#{error.class.name}: #{error.message.lines.first.to_s.strip})"
        )
      end
      private :core_root_build_error

      # Tell the user, once per run, which of their `signature_paths:` `.rbs` files were skipped because they
      # do not parse ({RbsLoader.add_project_signatures} quarantines them so the rest of the env survives). A
      # skipped file's types are absent, so calls into them read `Dynamic[top]` — silently, without this. This
      # is the visibility half of the fix: a shrinking diagnostic count must never be mistaken for a clean run
      # when it actually means "your sig/ stopped loading". No-op when `signature_paths:` is empty (the cost is
      # then a single empty-set check) or every file parses.
      #
      # `rigor check` ALSO reports this as the `rbs.coverage.quarantined-signature` diagnostic, which is what
      # reaches JSON / SARIF / CI annotations / the LSP. The banner is kept because the commands that build an
      # env WITHOUT producing a diagnostic stream (`coverage`, `sig-gen`) have no other channel, and a silently
      # degraded env is exactly what misleads there too.
      def warn_about_quarantined_signatures
        return if @state[:quarantine_warned]

        quarantined = quarantined_signatures
        return if quarantined.empty?

        @state[:quarantine_warned] = true
        listed = quarantined.first(QUARANTINE_WARN_LIMIT)
        more = quarantined.size - listed.size
        lines = listed.map { |_path, first_line| "    - #{first_line}" }
        lines << "    … and #{more} more" if more.positive?
        warn(
          "rigor: skipped #{quarantined.size} RBS file(s) under `signature_paths:` (unparseable or\n  " \
          "duplicated against bundled RBS). They were QUARANTINED so the rest of your RBS env\n  " \
          "still loads, but the types they declare are absent — calls into them read\n  " \
          "`Dynamic[top]`, so coverage and diagnostics are reduced. Fix the parse error(s) or\n  " \
          "remove the conflicting declaration(s) to restore that coverage:\n" \
          "#{lines.join("\n")}"
        )
      end

      # The stderr twin of {#rbs_inline_dropped_diagnostics}: name, once per run, the inline-synthesized sources
      # whose RBS the loader dropped — unparseable, or colliding with a declaration another signature source already
      # made (the explicit `.rbs` wins). Without this the drop is silent, and "my `#:` annotation does nothing" has no
      # visible cause. Reads the derived {#virtual_rbs_reported}, so a cache HIT warns identically.
      def warn_about_virtual_rbs_collisions
        return if @state[:virtual_collision_warned]

        dropped = virtual_rbs_reported
        return if dropped.empty?

        @state[:virtual_collision_warned] = true
        warn(
          "rigor: dropped inline-RBS contribution(s) from #{dropped.size} file(s); their annotations do not bind:\n" \
          "#{InlineRbsDrops.describe(dropped, limit: QUARANTINE_WARN_LIMIT)}"
        )
      end

      # Records the total RBS-environment build failure captured in {#env}'s rescue so the analysis layer can
      # surface it as the `rbs.coverage.environment-build-failed` diagnostic (the twin of
      # {#quarantined_signatures}: quarantine keeps the env alive minus one file, a total failure collapses the
      # WHOLE env to nil, so every type-of query degrades to `Dynamic[top]` and most rules stop firing). Stored
      # as `[error_class_name, first_error_line, conflicting_buffer_names]`. The buffer names are lifted off a
      # `RBS::DuplicatedDeclarationError#decls` — the typical failure, a `signature_paths:` entry redeclaring a
      # constant/class Rigor's bundled RBS already ships — so the diagnostic can name the colliding files.
      def record_env_build_failure(error)
        first_line = error.message.to_s.lines.first.to_s.strip
        @state[:env_build_failure] = [error.class.name, first_line, env_build_conflict_buffers(error)].freeze
      end

      # The buffer (file) names carried by the colliding declarations of a `RBS::DuplicatedDeclarationError`, so
      # the diagnostic names the conflicting signature files rather than guessing. A buffer name is a `String`
      # path for a project `signature_paths:` file and a `Pathname` for a bundled RBS file, so each is coerced
      # to `String`. Other RBS build errors carry no `.decls`; they yield an empty list and the diagnostic
      # falls back to the message's first line alone.
      def env_build_conflict_buffers(error)
        return [].freeze unless error.respond_to?(:decls)

        error.decls.filter_map { |decl| decl.location&.buffer&.name }.map(&:to_s).uniq.freeze
      rescue ::RBS::BaseError, StandardError
        [].freeze
      end

      def warn_about_env_build_failure_once(error)
        return if @state[:env_build_warned]

        @state[:env_build_warned] = true
        first_line = error.message.to_s.lines.first.to_s.strip
        warn(
          "rigor: RBS environment build failed: #{error.class}: #{first_line}\n  " \
          "Likely cause: a `signature_paths:` entry redeclares a constant or class\n  " \
          "already shipped by Rigor's bundled RBS (Ruby core / stdlib / gem-bundled\n  " \
          "RBS / `data/vendored_gem_sigs/`). Rigor will continue analyzing with no\n  " \
          "RBS env in scope, so most type-of queries will return `Dynamic[top]` and\n  " \
          "most rule diagnostics will not fire. Remove the conflicting `.rbs` from\n  " \
          "your `signature_paths:` to restore type coverage."
        )
      end

      def cached_env
        require_relative "../cache/rbs_environment"
        Cache::RbsEnvironment.fetch(loader: self, store: cache_store)
      end

      # Full tables of `RBS::Definition` per class for the {#prewarm} / {#reflection} consumers (ADR-15
      # Phase 2b/4b.x), which need every definition materialised up front. Built from the (cached) env via
      # `RBS::DefinitionBuilder` — ADR-54 WD1 retired the disk blobs these used to `Marshal.load` (building
      # all definitions from a cached env is faster), so the eager-table cost is now a compute, not a load.
      # Keys stay in `RBS::TypeName#to_s` form (top-level prefixed `"::Hash"`) — the shape
      # {Environment::Reflection} documents.
      #
      # {#during_internal_demand} (issue #696) — these two walk EVERY known class, so a failure they hit is a
      # failure of the sig set, not of anything the run asked about, and it must not reach
      # {#definition_build_failures}. The stderr fallback stays armed, but {#during_internal_demand} folds
      # every failure found by one outermost walk into one bounded summary (issue #718).
      def instance_definitions_table
        @state[:instance_definitions_table] ||= during_internal_demand do
          build_definitions_table { |name| build_instance_definition(name) }
        end
      end

      def singleton_definitions_table
        @state[:singleton_definitions_table] ||= during_internal_demand do
          build_definitions_table { |name| build_singleton_definition(name) }
        end
      end

      def build_definitions_table
        table = {}
        each_known_class_name do |name|
          definition = yield(name)
          table[name] = definition if definition
        end
        table
      end

      def ancestor_capture
        @state[:ancestor_capture] ||= AncestorCapture.new(self, env, builder.ancestor_builder)
      end

      def builder
        @state[:builder] ||= RBS::DefinitionBuilder.new(env: env)
      end

      def build_env
        self.class.build_env_for(
          libraries: @libraries,
          signature_paths: @signature_paths,
          virtual_rbs: @virtual_rbs,
          deferred_signature_paths: @deferred_signature_paths,
          project_signature_paths: @project_signature_paths,
          core_root: @core_root,
          subordinate_signature_paths: @subordinate_signature_paths,
          library_signature_paths: @library_signature_paths
        )
      end

      def build_instance_definition(class_name)
        rbs_name = parse_type_name(class_name)
        return nil unless rbs_name
        return nil if env.nil?

        rbs_name = canonical_module_name(rbs_name)
        return nil unless env.class_decls.key?(rbs_name)

        definition = builder.build_instance(rbs_name)
        # Issue #3954 — post-build walk for the lazy-builder lines; see {#reject_unresolved_definition}.
        reject_unresolved_definition(class_name, rbs_name, definition)
      rescue ::RBS::BaseError => e
        store_definition_build_detail(class_name, e)
        warn_about_definition_build_failure(class_name, e)
        nil
      end

      def build_singleton_definition(class_name)
        rbs_name = parse_type_name(class_name)
        return nil unless rbs_name
        return nil if env.nil?

        rbs_name = canonical_module_name(rbs_name)
        return nil unless env.class_decls.key?(rbs_name)

        # rbs's `AncestorBuilder#singleton_ancestors` has no cycle check: a class whose superclass chain loops
        # (`class S < ::S`, which a collection copy of the same class used to hide, #2441) recurses until the stack
        # runs out and aborts the run, where `#instance_ancestors` raises `RBS::RecursiveAncestorError`. Walking the
        # instance side first turns the loop into that error, so it is this class's build failure. Memoised by the
        # builder, so a class whose instance side was already built pays nothing. Any other stack exhaustion stays
        # fatal: it depends on how deep the analysis already was, and must not be memoised as a build failure.
        if env.class_decls[rbs_name].is_a?(::RBS::Environment::ClassEntry)
          builder.ancestor_builder.instance_ancestors(rbs_name)
        end
        definition = builder.build_singleton(rbs_name)
        # Issue #3954 — the singleton twin of {#build_instance_definition}'s post-build walk.
        reject_unresolved_definition(class_name, rbs_name, definition)
      rescue ::RBS::BaseError => e
        store_definition_build_detail(class_name, e)
        warn_about_definition_build_failure(class_name, e)
        nil
      end

      # Issue #3954 — rbs 4.3's builder resolves method types lazily and tolerates a name no declaration
      # provides instead of raising `NoTypeFoundError` at build, so the #997 detail recording the eager raise
      # fed now runs off {.first_unresolved_reference}'s walk. Gated to the lazy line on purpose: on the eager
      # lines the builder's own raise already covers the positions it validates. Both sides run the same
      # instance-side walk, as the eager builder did (#4102): a singleton-only reference is one it never
      # validated, and validating it would degrade classes the eager lines have always kept (the sig/
      # provenance corpus drifted on exactly that). A hit degrades the definition exactly like that raise:
      # the detail is stored, the warning fires, and the built definition is discarded for nil.
      def lazy_builder_line?
        self.class.lazy_builder_line?
      end

      def reject_unresolved_definition(class_name, rbs_name, definition)
        return definition unless lazy_builder_line?

        missing = self.class.first_unresolved_reference(env, env.class_decls[rbs_name])
        return definition unless missing

        error = ::RBS::NoTypeFoundError.new(type_name: missing[0], location: missing[1])
        store_definition_build_detail(class_name, error)
        warn_about_definition_build_failure(class_name, error)
        nil
      end

      # Issue #696 — the DETAIL half of the same rescue: what went wrong for this class, remembered so
      # {#definition_build_failures} can report it. Split from the REPORTING decision on purpose, and the
      # split is the whole fix.
      #
      # Recording in the rescue is wrong in both directions at once. Too loud: `#prewarm` and the cached
      # table producers walk EVERY known class, so on a cold store they enter this rescue for every class a
      # collision took down — 1,336 of them for one `class Object` duplicate — and the diagnostic named all
      # of them under `--workers=N` with a cold cache while naming 3 under every other configuration. Too
      # quiet: {#instance_definition} memoises the nil, so once that walk has run, the FIRST real demand
      # never re-enters the rescue and would record nothing at all.
      #
      # So the rescue only remembers, keyed by the `::`-stripped name (the eager walk spells it `::Acme`,
      # a dispatch site spells it `Acme`, and they are one class — the {#synthesized_namespaces}
      # convention), and {#report_definition_build_failure} decides. Every side's detail is kept, not the
      # first one written (issue #1902): the instance and singleton sides can fail for DIFFERENT reasons
      # (a duplicated `def self.s` and a duplicated `def i` on one class), and which side a run demands first
      # depends on which files it analysed, so first-writer-wins made the reported tuple — and with it the
      # message's "First failure", advice and file list — differ between a cold run and a warm recheck.
      def store_definition_build_detail(class_name, error)
        key = class_name.to_s.delete_prefix("::")
        details = ((@state[:definition_build_details] ||= {})[key] ||= [])
        details << [key, error.class.name.to_s, definition_build_member(error),
                    definition_build_conflict_buffers(error, key), unresolved_type_name_detail(error),
                    variable_mixin_count(error, key)].freeze
      end

      # Issue #997 — the `RBS::NoTypeFoundError` twin of {#definition_build_member}: `nil` for every other
      # error class, so the cached tuple gains a populated fifth slot only for the failure kind it
      # distinguishes — "one declaration names a type that does not exist" from "two declarations collide"
      # ({DiagnosticAggregator#definition_build_advice}, which folds this in).
      #
      # Computed once, at RAISE time, and frozen into the cached detail rather than re-derived when a warm
      # run replays the tuple from {IncrementalSnapshot} — there is no live `RBS::NoTypeFoundError` to
      # re-inspect on that path, only the plain strings this method already reduced it to.
      #
      # `[token, location, refinement_hint]`:
      # - `token` is the unresolved name exactly as `RBS::NoTypeFoundError#type_name` carries it — the ONLY
      #   name that ever reaches RBS. A hyphenated payload (`finite-float`) is truncated to its first
      #   segment by rbs-inline's own tolerant type parse (`RBS::Parser.parse_type(..., require_eof: false)`
      #   stops at the first complete type and silently discards the rest), so `-float` never becomes a
      #   token RBS itself can name or complain about.
      # - `location` is `error.location.to_s` verbatim (`"virtual:rbs-inline:<path>:line:col...line:col"`)
      #   — the position the error already carries, per issue #997, named rather than re-derived. It is a
      #   position in the SYNTHESIZED buffer for an inline annotation, not necessarily the `.rb` line the
      #   author wrote: {Effects::InlineAnchor} maps a known `%a{...}` spelling back by ordinal, which does
      #   not apply to an arbitrary broken type token, so no such mapping is attempted here.
      # - `refinement_hint` is the full compound name (`"finite-float"`) when the SAME synthesized buffer —
      #   rbs-inline re-emits the author's original `# @rbs name: TYPE` comment verbatim above the member it
      #   generates — carries `token` immediately followed by a hyphenated continuation that is ITSELF a
      #   registered {Builtins::ImportedRefinements} name; `nil` otherwise. Exact-match only: a near-miss
      #   compound name says nothing, so a coincidental `token-suffix` that is not a real refinement can
      #   never manufacture a misleading "did you mean" (false positives outrank worst-case reading).
      def unresolved_type_name_detail(error)
        return nil unless error.is_a?(::RBS::NoTypeFoundError)

        token = error.type_name.to_s.delete_prefix("::")
        [token, error.location&.to_s, refinement_hint_for(token, error)].freeze
      rescue ::RBS::BaseError, StandardError
        nil
      end

      # The buffer rbs-inline synthesized still carries the author's own comment line verbatim (the
      # "annotation echo" {Effects::InlineAnchor} documents), so a hyphenated refinement name truncated out
      # of the parsed type ({#unresolved_type_name_detail}) is still readable a few characters further along
      # the SAME text the error's own location already points into.
      def refinement_hint_for(token, error)
        return nil if token.empty?

        content = error.location&.buffer&.content
        return nil if content.nil?

        candidate = content[/\b#{Regexp.escape(token)}-[A-Za-z0-9][\w-]*/]
        return nil if candidate.nil?

        Builtins::ImportedRefinements.known?(candidate) ? candidate : nil
      rescue ::RBS::BaseError, StandardError
        nil
      end

      # Issue #696 — the REPORTING half: promote a remembered detail into {#definition_build_failures}
      # because something the run was actually doing asked for this class's definition and got nothing.
      #
      # Called from {#instance_definition} / {#singleton_definition} — the demand entries — rather than from
      # the rescue, so it fires on a MEMO HIT too. That is what survives a pre-warm: the walk builds the
      # definition, fails, memoises nil, and never enters the rescue again, but the next real demand still
      # reads nil here and still reports. Reporting from the rescue could only ever see the first build.
      #
      # Silent inside a whole-universe walk ({#during_internal_demand}): a producer that touches every known
      # class is asking a question the RUN did not ask, and letting it contribute makes the reported class
      # list depend on whether a cache was cold — the same project saying different things under
      # `--workers=N` than under `--workers=0`, which is the defect this diagnostic exists to end.
      def report_definition_build_failure(class_name)
        return if @state[:internal_demand]

        details = @state[:definition_build_details]
        return if details.nil?

        key = class_name.to_s.delete_prefix("::")
        return if details[key].nil?

        reported = (@state[:definition_build_reported] ||= {})
        return if reported[key]

        reported[key] = true
        attempt_both_definition_sides(class_name)
        canonical = details[key].min_by { |candidate| self.class.definition_build_detail_order(candidate) }
        (@state[:definition_build_failures] ||= []) << canonical
      end

      # Issue #1902 — a reported class's tuple is chosen from BOTH sides' failures, so the side this demand
      # did not ask for is built here too. Without it, the candidate set would be whatever sides the run
      # happened to demand, and a recheck whose closure touches only `Berry.s` would report the singleton
      # side's reason where the full run, which also demanded `Berry.new.i`, reported the instance side's.
      # An internal demand: it decides WHICH reason is shown for a class the analysis already demanded, never
      # WHETHER a class is reported, so the set #696 binds to the analysis's own demand is unchanged.
      def attempt_both_definition_sides(class_name)
        during_internal_demand do
          instance_definition(class_name)
          singleton_definition(class_name)
        end
      end

      # Marks a definition demand that is RIGOR'S OWN, not the analysed program's, so
      # {#report_definition_build_failure} stays silent for the duration.
      #
      # The diagnostic reports classes whose METHOD SURFACE the analysis asked to resolve — that is what its
      # message promises, and it is the only demand set that does not vary with how the run was invoked. Two
      # kinds of demand are Rigor's own and must be excluded:
      #
      # - a whole-universe cache producer ({#prewarm}'s tables), which asks about every known class;
      # - the hierarchy oracle's ancestry lookup ({#ancestor_names_for}), which asks whether two classes are
      #   ordered, not whether either one's methods resolve.
      #
      # Both were cache-state-dependent before this, and each produced a DIFFERENT class list per
      # configuration for the same project — the second one on the DEFAULT `--workers=0` path (issue #696
      # review, second pass).
      #
      # Save-and-restore rather than a bare flag: `#prewarm` wraps a body whose members wrap themselves, and
      # a nested demand must not un-mark its caller on the way out. A successful outermost exit flushes the
      # deferred stderr summary; an outermost exit that raises keeps the detailed fallback banner armed even
      # when an earlier internal-demand episode already emitted the loader-instance summary.
      #
      # Per LOADER, not per thread. Nesting and a raise mid-demand are both handled, and the fork pool forks
      # after `#prewarm` returns, so no CLI path shares a loader across concurrent analyses. An in-process
      # host that did (`language_server/debouncer.rb` runs analysis on a `Thread`) could have one analysis
      # silence another's reporting; not reachable today, and not worth a thread-local until it is.
      def during_internal_demand
        previous = @state[:internal_demand]
        outermost = !previous
        if outermost
          @state[:definition_build_deferred_count] = 0
          @state[:definition_build_deferred_first] = nil
        end
        @state[:internal_demand] = true
        # `rescue`/`else` keeps the normal block result precise for the analyzer; the pending marker covers
        # non-local exits (e.g. `throw`) that unwind through `ensure` without entering either branch.
        @state[:internal_demand_status] = :pending if outermost
        begin
          result = yield
          @state[:internal_demand_status] = :completed if outermost
        rescue StandardError, ScriptError => e
          @state[:internal_demand_status] = :aborted if outermost
          warn_about_aborted_definition_build_failures if outermost
          raise e
        else
          warn_about_deferred_definition_build_failures if outermost
          result
        ensure
          @state[:internal_demand] = previous
          warn_about_aborted_definition_build_failures if outermost && @state[:internal_demand_status] == :pending
        end
      end

      # The third twin of {#warn_about_quarantined_signatures} / {#warn_about_virtual_rbs_collisions}: name,
      # once per class per loader, a `RBS::DefinitionBuilder` failure caught in
      # {#build_instance_definition} / {#build_singleton_definition}'s rescue. Without it, `class_known?`
      # stays true (it only consults {#known_class_names_set}, never a definition build), so every call on
      # the class — real methods and typos alike — silently degrades to `Dynamic[top]`.
      #
      # STRUCTURAL DIVERGENCE from its two siblings: they fire from the single central site at the end of
      # {#env}, because the whole env is built eagerly and every quarantine/collision is already known by
      # then. Definition builds are LAZY (ADR-54 WD1 — built on demand per class the FIRST time a caller asks,
      # long after {#env} has already run), so there is no later central checkpoint to fire from before the
      # affected classes even exist. An ordinary demand therefore warns inline at the rescue site; Rigor's
      # own internal demand defers until its outermost boundary and collapses the whole walk to one summary
      # (issue #718). Both routes share `@state[:definition_build_warned]` (keyed by normalized class name),
      # so the instance and singleton sides — and any re-entry once the per-loader-instance definition caches memoize
      # the failure — count or warn at most once per class name, cache-hit runs included.
      #
      # `@state` is per LOADER INSTANCE, not process-global. A fork-pool prewarm finishes before the fork, so
      # that loader instance emits its summary once in the parent and its dedupe state is inherited by the
      # workers. A separate loader instance (for example, a parameter-inference pre-pass) has its own summary
      # budget. A failure first reached by an ordinary demand can still warn once in each worker that reaches
      # it; deduplicating that across processes is out of scope here — see [#295](https://github.com/rigortype/rigor/issues/295).
      def warn_about_definition_build_failure(class_name, error)
        warned = (@state[:definition_build_warned] ||= {})
        key = class_name.to_s.delete_prefix("::")
        return if warned[key]

        warned[key] = true
        if @state[:internal_demand]
          @state[:definition_build_deferred_count] = @state.fetch(:definition_build_deferred_count, 0) + 1
          @state[:definition_build_deferred_first] ||= [class_name.to_s, error]
          return
        end

        warn(definition_build_failure_warning(class_name, error))
      end

      def definition_build_failure_warning(class_name, error)
        first_line = error.message.to_s.lines.first.to_s.strip
        buffers = definition_build_conflict_buffers(error, class_name)
        collisions =
          if buffers.empty?
            ""
          else
            listed = buffers.first(QUARANTINE_WARN_LIMIT)
            more = buffers.size - listed.size
            lines = listed.map { |name| "    - #{signature_source_label(name)}" }
            lines << "    … and #{more} more" if more.positive?
            "\n  Colliding declaration(s):\n#{lines.join("\n")}"
          end
        "rigor: RBS definition build failed for `#{class_name}`: #{error.class}: #{first_line}\n  " \
          "Rigor still treats the class as known, so calls into it now silently degrade to\n  " \
          "`Dynamic[top]` — real methods and typos alike — instead of resolving normally.#{collisions}"
      end

      # Issue #2440 — a `virtual:<plugin>:<path>` buffer named by the `.rb` file it was synthesized from.
      def signature_source_label(name)
        prefix, plugin_id, path = name.to_s.split(":", 3)
        return name.to_s unless prefix == "virtual" && plugin_id && path && !path.empty?

        "#{path} (inline RBS via #{plugin_id})"
      end

      def warn_about_deferred_definition_build_failures
        return if @state[:definition_build_summary_warned]

        count = @state[:definition_build_deferred_count]
        return if count.nil? || count.zero?

        @state[:definition_build_summary_warned] = true
        first_class, first_error = @state[:definition_build_deferred_first]
        affected = if count == 1
                     "1 class affected"
                   else
                     more = count - 1
                     noun = more == 1 ? "class" : "classes"
                     "… and #{more} more #{noun} affected (#{count} total)"
                   end
        warn(
          "#{definition_build_failure_warning(first_class, first_error)}\n  " \
          "Internal whole-universe demand found #{affected}; the " \
          "`rbs.coverage.definition-build-failed` diagnostic reports the classes the analysis demanded and " \
          "the culprit member and signature files."
        )
      end

      def warn_about_aborted_definition_build_failures
        count = @state[:definition_build_deferred_count]
        return if count.nil? || count.zero?

        first_class, first_error = @state[:definition_build_deferred_first]
        warn(definition_build_failure_warning(first_class, first_error))
      end

      # The definition-build twin of {#env_build_conflict_buffers}: the declaration source file(s) named by a
      # `RBS::DefinitionBuilder` failure, so {#warn_about_definition_build_failure} can name the colliding
      # declarations rather than only the exception's class and message. The payload shape varies by error
      # class (`references/rbs`'s `lib/rbs/errors.rb`): `DuplicatedMethodDefinitionError` and
      # `InvalidOverloadMethodError` carry `#members` (each with a `#location`);
      # `DuplicatedInterfaceMethodDefinitionError` carries a single `#member`; most others
      # (`NoSuperclassFoundError`, `UnknownMethodAliasError`, `RecursiveAncestorError`, …) carry only a bare
      # `#location`. A duplicated instance variable carries one location and a `SuperclassMismatchError` none,
      # so both read the class entry's declarations for the other side (#2440). Falls back to an empty list —
      # the warning still names the class and the exception's own message — for the remainder.
      def definition_build_conflict_buffers(error, class_name = nil)
        definition_build_error_locations(error, class_name)
          .compact.filter_map { |loc| loc.buffer&.name }.map(&:to_s)
          .reject { |name| name == CACHED_LOCATION_BUFFER_NAME }.uniq.freeze
      rescue ::RBS::BaseError, StandardError
        [].freeze
      end

      # The `RBS::Location`s an error carries, by whichever accessor its class happens to expose (see the
      # shape survey above). Split out so the buffer-name extraction reads as one pipeline.
      def definition_build_error_locations(error, class_name = nil)
        return Array(error.members).map(&:location) if error.respond_to?(:members) && error.members
        return [error.member.location] if error.respond_to?(:member) && error.member
        # `VariableDuplicationError` is younger than the rbs floor the gemspec allows.
        if defined?(::RBS::VariableDuplicationError) && error.is_a?(::RBS::VariableDuplicationError)
          return variable_duplication_locations(error, class_name)
        end
        return superclass_mismatch_locations(error) if error.is_a?(::RBS::SuperclassMismatchError)
        return [error.location] if error.respond_to?(:location)

        []
      end

      # Issue #2440 — a duplicated `@x` / `self.@x` carries the location of ONE of its two declarations, so
      # the file list named only that side (typically the `virtual:rbs-inline:` buffer, leaving out the
      # committed `.rbs` the user can actually edit). The class entry's declarations name the rest: every
      # declaration of the class that declares the same variable, of the same kind. When the variable's
      # owner is a module the failing class mixes in (rbs counts it once per declaration that does), the
      # declarations of the failing class that mix that module in are named too: they are the duplicate.
      def variable_duplication_locations(error, class_name = nil)
        [error.location, *variable_declarations(error).map(&:location), *mixin_locations(class_name, error.type_name)]
      end

      # Every declaration of the variable the error names, of the error's kind, in its owner's entry.
      def variable_declarations(error)
        member_class =
          if error.is_a?(::RBS::ClassInstanceVariableDuplicationError)
            ::RBS::AST::Members::ClassInstanceVariable
          else
            ::RBS::AST::Members::InstanceVariable
          end
        class_entry_decls(error.type_name).flat_map do |decl|
          decl_members(decl).select { |m| m.instance_of?(member_class) && m.name == error.variable_name }
        end
      end

      # Issue #2440 — how many times `class_name`'s own declarations mix in the module that owns the
      # duplicated variable, when that is what duplicated it: the owner is another module, it declares the
      # variable exactly once, and the class mixes it in at least twice (in one declaration or across
      # several). nil otherwise — a variable duplicated in the owner itself and inherited (`Sub < Base`)
      # is not a double mixin. Carried in the failure tuple's sixth slot so the advice can tell the two
      # apart on a replayed tuple too.
      def variable_mixin_count(error, class_name)
        return nil unless defined?(::RBS::VariableDuplicationError) && error.is_a?(::RBS::VariableDuplicationError)

        owner = parse_type_name(class_name)
        return nil if owner.nil? || owner == error.type_name
        return nil unless variable_declarations(error).size == 1

        count = class_entry_decls(owner).sum do |decl|
          decl_members(decl).count { |m| mixin_of?(m, error.type_name) }
        end
        count >= 2 ? count : nil
      rescue ::RBS::BaseError, StandardError
        nil
      end

      MIXIN_MEMBERS = [::RBS::AST::Members::Include, ::RBS::AST::Members::Extend,
                       ::RBS::AST::Members::Prepend].freeze
      private_constant :MIXIN_MEMBERS

      # `resolve_type_names` has made every mixin name absolute.
      def mixin_of?(member, module_name)
        MIXIN_MEMBERS.any? { |klass| member.is_a?(klass) } && member.name == module_name
      end

      def mixin_locations(class_name, module_name)
        return [] if class_name.nil?

        owner = parse_type_name(class_name)
        return [] if owner.nil? || owner == module_name

        class_entry_decls(owner).filter_map do |decl|
          decl.location if decl_members(decl).any? { |m| mixin_of?(m, module_name) }
        end
      end

      def decl_members(decl)
        decl.respond_to?(:members) ? Array(decl.members) : []
      end

      # Issue #2440 — `SuperclassMismatchError` carries the class entry and no location of its own: the
      # colliding declarations are the ones that name a superclass. {.entry_declarations} reads the entry on
      # both rbs majors (`each_decl` on 4.x, `MultiEntry::D` wrappers on 3.x).
      def superclass_mismatch_locations(error)
        decls = self.class.entry_declarations(error.entry)
        decls.select { |decl| decl.respond_to?(:super_class) && decl.super_class }.map(&:location)
      end

      def class_entry_decls(type_name)
        entry = env&.class_decls&.[](type_name)
        entry.nil? ? [] : self.class.entry_declarations(entry)
      end

      # The member the failure is ABOUT, taken off the error object rather than parsed out of its message.
      #
      # Issue #696 — the message cannot serve here. It is built from `RBS::Location`s, and the ADR-54 env
      # cache drops their POSITIONS, so a warm run's message would name no line and the same project would
      # report different text cold and warm. These accessors are `RBS::TypeName`s and Symbols, so they
      # survive the marshal round trip unchanged — and they name the class that actually CARRIES the
      # duplicate, which the failed-class list does not: a collision on `::Object#blank?` fails `String`,
      # `Integer` and `Array`, none of which is where the fix goes. (The buffer NAME does survive, since the
      # second review pass; it is the file list that uses it, not this.)
      #
      # Shapes vary by error class (`references/rbs`'s `lib/rbs/errors.rb`): the two duplicated-definition
      # errors expose `#qualified_method_name` directly; `InvalidOverloadMethodError` has `#type_name` +
      # `#method_name`; `UnknownMethodAliasError` and `NoSuperclassFoundError` have `#type_name`;
      # `SuperclassMismatchError` has `#name`. `RecursiveAncestorError` has none of them and yields nil, and
      # the diagnostic then omits the clause rather than inventing one.
      def definition_build_member(error)
        return error.qualified_method_name.to_s if error.respond_to?(:qualified_method_name)

        type_name = error.respond_to?(:type_name) ? error.type_name : nil
        type_name ||= error.respond_to?(:name) ? error.name : nil
        return nil if type_name.nil?

        method_name = error.respond_to?(:method_name) ? error.method_name : nil
        method_name.nil? ? type_name.to_s : "#{type_name}##{method_name}"
      rescue ::RBS::BaseError, StandardError
        nil
      end

      # Resolve an RBS class/module ALIAS to its canonical declared name. `class Mutex = Thread::Mutex`
      # lives only in `class_alias_decls`, so `class_known?` reports it (it checks that table) but the
      # definition builder — which only knows `class_decls` — could not enumerate its methods, leaving alias
      # classes (`Mutex`, and any `X = Y`) with no resolvable method surface. Normalising via the env (RBS's
      # own alias resolution) before the `class_decls` guard fixes dispatch AND the `call.undefined-method`
      # existence check on them. A non-alias name, or one that does not normalise, is returned unchanged.
      def canonical_module_name(rbs_name)
        return rbs_name unless env.class_alias_decls.key?(rbs_name)

        env.normalize_module_name?(rbs_name) || rbs_name
      rescue ::RBS::BaseError
        rbs_name
      end

      # Memoised on `@state` (the per-loader store also holding `:env` / `:builder`): `RBS::TypeName.parse`
      # is a pure, deterministic function of the normalised string, and the `RBS::TypeName` it returns is a
      # frozen value object safe to share across callers (every consumer only reads it —
      # `env.class_decls.key?` / `builder.build_*`). The same handful of class names are parsed on nearly
      # every call-site dispatch, so this was a top allocation site; caching the immutable result (nil
      # included) removes it.
      def parse_type_name(name)
        s = name.to_s
        return nil if s.empty?

        s = "::#{s}" unless s.start_with?("::")
        cache = (@state[:type_name_cache] ||= {})
        return cache[s] if cache.key?(s)

        cache[s] =
          begin
            RBS::TypeName.parse(s)
          rescue ::RBS::BaseError
            nil
          end
      end

      def compute_class_known(name)
        rbs_name = parse_type_name(name)
        return false unless rbs_name
        return false if env.nil?

        # `RBS::Environment#class_decls` after `resolve_type_names` holds entries for both classes AND
        # modules; the gem unifies them under one map post-resolution. Aliases live in their own table.
        env.class_decls.key?(rbs_name) || env.class_alias_decls.key?(rbs_name)
      rescue ::RBS::BaseError
        false
      end
    end
  end
end
