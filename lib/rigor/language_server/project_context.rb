# frozen_string_literal: true

require "tempfile"

require_relative "../environment"
require_relative "../project_environment"
require_relative "../cache/store"
require_relative "../analysis/runner"
require_relative "../analysis/incremental_session"
require_relative "../cache/incremental_snapshot"
require_relative "../effects/identity"
require_relative "../analysis/path_expansion"
require_relative "../protection/discovery_seed"
require_relative "../config_audit"
require_relative "../cache/file_digest"
require_relative "position_index_cache"
require_relative "corpus_cache"
require_relative "mixin_scans"
require_relative "world_epoch"
require_relative "../source/project_parse"

module Rigor
  module LanguageServer
    # Per-session cache of the project-wide analyzer state the LSP reads on every request — chiefly the
    # `Environment` (with its ~100-300ms RBS env build), a read-only `Cache::Store` that lets the runner hit
    # the on-disk RBS cache without writing back, and (since the pre-pass cache slice) a frozen
    # {Rigor::Analysis::ProjectScan} snapshot covering the plugin registry, dependency-source index,
    # pre-pass scanner outputs and (since #1038) the compiled template-unit index.
    #
    # The pre-pass scan lets `DiagnosticPublisher#run_analysis` build a `Runner` with `prebuilt:` so per-buffer
    # publishes skip plugin `#prepare`, the synthetic-method scanner, the project-patched scanner, and the
    # dependency-source walker — and, since #1038, the template-unit transform: a publish recompiles only a
    # template that moved on disk since the scan was built (plus the buffer's own, always), rather than every
    # view in the project. For projects with substrate plugins / opt-in dependency source / sizeable
    # `pre_eval:` configuration this cuts publish wall time substantially — for the trivial case the savings
    # are small (the per-publish path is already ≈2ms once Environment is warm).
    #
    # Invalidation:
    # - Every whole-project round (`#project_diagnostics`) re-reads the configuration and compares the
    #   incremental snapshot fingerprint and the `effects:` identity with the ones its session was primed with,
    #   re-baselining on any change — so no file watcher or `didChangeConfiguration` is needed for
    #   `.rigor.yml`, `sig/`, `pre_eval:` or lockfile edits (#1613).
    # - Every position request first checks what the world was built from against the disk (#3634): the listing
    #   of the configured paths, the project's signature files, and every file a loaded plugin read through its
    #   `IoBoundary`. A move drops the world, as below, without bumping the generation.
    # - The first whole-project round compares its key with the one the world was built under, so an input edited
    #   between a position request's build and that round re-baselines too (#3658).
    # - `#invalidate!` drops the cached environment AND project scan + bumps the generation counter; the next
    #   reader rebuilds. Watched-file changes (`workspace/didChangeWatchedFiles`) and configuration refreshes
    #   (`workspace/didChangeConfiguration`) both trigger this — the next publish observes the new project
    #   state.
    # - Every drop moves the world epoch ({WorldEpoch}), and so does a save round's reload of a configuration whose
    #   content moved (#3731). A world field is built once per epoch, by its first reader, while later readers wait
    #   (#3730); a build that started under an older epoch installs nothing, so a build that read the old
    #   `.rigor.yml` cannot outlive the save round that dropped its world.
    # - The cache store is NOT invalidated on file change — it's content-addressed (digests over file
    #   contents), so stale entries naturally lose their key match. We DO keep a single Store instance across
    #   the session so the in-process memo serves repeat reads cheaply.
    #
    # Editor-mode trade-off: the cached `project_scan` was built without any `buffer:` binding so scanners
    # observed on-disk bytes for every project file (including the file the user is editing right now). Edits
    # to a file that itself declares `Plugin::Macro::HeredocTemplate` consumers or `pre_eval:`-listed methods
    # are not visible until a watched-file change triggers `invalidate!`. The common editor flow (save → file
    # watch fires → publish) refreshes automatically; the rare in-flight edit to a substrate-DSL file is the
    # documented edge case.
    class ProjectContext # rubocop:disable Metrics/ClassLength
      # ADR-134 I8 — every field {#reset_world} clears, mapped to the {WorldToken} member that moves when the field is
      # rebuilt, or to nil for a field no position request reads (the save round's incremental session). The
      # feature and signature-name scans feed the environment's build and are cleared with it, as is the cache store
      # when a save round's reload moved the configuration (#3731); the real paths and the bundles are functions of
      # the configured paths and of the bytes at them. A field added to `reset_world`
      # is added here with the member that covers it, or the position-index cache serves across its change.
      WORLD_FIELDS = {
        environment: :environment, environment_features: :environment, disk_feature_files: :environment,
        disk_sig_names: :environment, signatures: :environment, project_scan: :project_scan,
        project_scanned_at: :project_scan,
        discovery_paths: :files, discovery_real_paths: :files, discovery_bundles: :files,
        incremental_session: nil, world_key: nil, cache_store: :environment
      }.freeze

      # What {#fold_view_for} answers: the seeded `scope` and the `fold` (tables, bundles, renames) it was seeded from.
      FoldView = Data.define(:scope, :fold)

      # `generation` is the invalidation counter: a long-running save round (#246) captures it on entry and
      # discards its result if it moved, so diagnostics computed against a world that has since been
      # invalidated never reach the editor.
      attr_reader :configuration, :generation

      # `configuration_loader` re-reads the configuration (e.g. `-> { Configuration.load(path) }`); a save round
      # calls it so an edit to `.rigor.yml` (or a file it `includes:`) reaches the server without a restart. Nil
      # keeps the configuration the context was built with.
      #
      # Both the given configuration and every reload go through {Configuration#for_editor}: the editor collects
      # no effects unless `.rigor.yml` writes `effects.lsp: true` (ADR-103 WD16 item 4).
      def initialize(configuration:, configuration_loader: nil)
        @configuration = configuration.for_editor
        @configuration_loader = configuration_loader
        @buffer_sources = {}
        @generation = 0
        @announced_config_warnings = Set.new
        @announce_lock = Mutex.new
        @world_watch = WorldWatch.new
        # Issue #3731 — the epoch every world field is built under. The fields start unbuilt (nil).
        @world = WorldEpoch.new(world_fields)
        @positions = PositionIndexCache.new(fold_view: method(:fold_view_for))
        @corpus_cache = CorpusCache.new
        @mixin_scans = MixinScans.new
        # #4183 — what {#catch_up} compares the configured files with; only a held reader calls it.
        @source_records = WorldWatch::Records.new
        @source_digests = nil
      end

      # #4183 (ADR-142 WD6) — brings a world held between requests up to the disk, for a reader that has no save
      # rounds (`rigor mcp`'s navigation tools). It runs what a save round runs first ({#project_diagnostics}: the
      # configuration is replaced by `configuration`, as just loaded, and the world key compared) and then the
      # editor's per-request check (#3634). A key that cannot be computed drops the world, as nothing shows it is
      # current. It also drops a world whose project scan read the sources or gem sources ({#sources_in_scan?}) when
      # they may have moved: a save round's reader gets a watched-file notification for that, this one gets none.
      #
      # Call it inside a request scope, before anything reads the world.
      def catch_up(configuration)
        reload_configuration(configuration)
        key = WorldWatch.world_key(@configuration)
        rebaseline_for(key, comparable: !key.first.nil?)
        revalidate_world(@configuration)
        return unless sources_in_scan?

        reset_world
        settle_world_reset
      end

      # #143 S4 — what go to definition reads of each project Ruby file, kept by digest ({CorpusCache}).
      attr_reader :corpus_cache

      # The mixin scan of each corpus file the references ledger reads, kept by content ({MixinScans}).
      attr_reader :mixin_scans

      # Issue #2231 — the {ConfigAudit} warnings for the configuration as last loaded that the editor has not been
      # shown yet, or an empty array. `rigor check` prints these on every run; the server is one long run, so it
      # announces each warning once: at `initialized` for the configuration it started with, and after a later reload
      # (every save round re-reads `.rigor.yml`) only the warnings that were not in the previous reload's set. The
      # comparison is by message, not by order, so reordering entries announces nothing, and fixing one of two
      # warnings does not show the other again. A warning that was fixed and then comes back is new and is shown.
      # Called from the dispatch thread and the save round's thread alike, hence the lock.
      def unannounced_config_warnings
        @announce_lock.synchronize do
          warnings = ConfigAudit.warnings(@configuration)
          fresh = warnings.reject { |warning| @announced_config_warnings.include?(warning.message) }
          @announced_config_warnings = warnings.to_set(&:message)
          fresh
        end
      end

      # Returns the cached `Rigor::Environment` for this session, building it on first access. The build
      # includes the project's full scan state (plugin registry, dependency-source index, synthetic-method /
      # project-patched indexes — drawn from {#project_scan}) AND every Bundler / RBS-collection axis the
      # runner consults at build time, so the resulting env is bit-for-bit equivalent to what `Runner.run`
      # would have built on its own.
      #
      # `DiagnosticPublisher` passes this env through `Runner.new(environment: …)` so per-buffer publishes
      # share one instance instead of repeating the `Environment.for_project` build per call (bundler
      # discovery, RbsLoader construction, signature_paths composition). Subsequent calls return the same
      # instance until `#invalidate!` drops the cache.
      #
      # The runner attaches its own per-call reporter pair onto the shared env's `Reporters` slot at the start
      # of each `#analyze_files` — so diagnostic events stay scoped to a single publish and do NOT accumulate
      # across publishes.
      #
      # Issue #3731 — built through the world epoch ({WorldEpoch#member}), and read back from the field it installed.
      def environment
        @world.member(:environment) { build_environment } until (held = @environment)
        held
      end

      # Returns the per-session read-only `Cache::Store`. Read-only so multiple LSP sessions against the same
      # project don't race on cache writes — same contract editor mode v1 already uses for the CLI
      # `--tmp-file` path.
      def cache_store
        @world.member(:cache_store) { Cache::Store.new(root: @configuration.cache_path, read_only: true) }
      end

      # Returns the cached {Rigor::Analysis::ProjectScan} for this session, building it lazily by spinning up a
      # project-only `Runner` (no buffer binding, no `paths` override) and calling `#prepare_project_scan`. The
      # cold build pays the full pre-pass cost once per generation; every subsequent
      # `Runner.new(prebuilt: project_scan)` skips it.
      def project_scan
        @world.member(:project_scan) { build_project_scan } until (held = @project_scan)
        held
      end

      # Issue #2147 — the cross-file discovery tables a per-buffer publish seeds its `Runner` with
      # (`discovery_seed:`, #260). A `prebuilt:` runner runs no discovery pass of its own, so without them every
      # class another file declares reads as an external ancestor and a publish answers differently from
      # `rigor check` over the same tree. The per-file bundles are walked once per generation; each publish
      # re-folds them with `buffer`'s file re-walked from the buffer's bytes
      # ({Protection::DiscoverySeed.tables_for_buffer}), so the buffer's own declarations win over its on-disk
      # ones, and a file whose bytes on disk moved since the bundles were built is re-walked too (its digest no
      # longer matches).
      #
      # The buffer's file is matched by its real path and handed to the fold under the buffer's own spelling: the
      # binding substitutes bytes only for a path spelled exactly as its logical path (the URI's absolute path),
      # while the configured paths may be relative (`lib`, the default) or reach the file through a symlink.
      #
      # ADR-134 WD7 — the fold's refreshed bundles replace the ones held here, so a file saved once is re-walked by
      # one fold and not by every later one. The buffer's own file keeps the bundle held for its bytes on disk.
      def discovery_seed_for(buffer) = discovery_fold_for(buffer).tables

      # #143 S2 — the fold {#discovery_seed_for} answers the tables of, whole: the tables, the per-file bundles the
      # fold read them from, keyed by the paths it read (the buffer's file under the buffer's logical path, with the
      # bundle of the buffer's bytes), and the compact-header renames. A site reader takes the bundles from here
      # (`Reflection::DefinitionSites.for_fold`); nothing folds a second time for them.
      def discovery_fold_for(buffer)
        epoch = @world.current
        configured = discovery_paths
        # Every entry that reaches the buffer's file is respelled, so a file configured under two roots (`lib` and a
        # symlink to it) is not folded from disk through the second.
        spelled = Protection::DiscoverySeed.respell_for_buffer(configured, buffer, real_paths: discovery_real_paths)
        held = discovery_bundles
        # Issue #3712 — a file whose re-walk defects contributes nothing instead of failing the publish.
        fold, = targeting_ruby do
          Protection::DiscoverySeed.fold_contained(paths: spelled, bundles: held, buffer: buffer,
                                                   constant_sources: true)
        end
        # Skipped when the world was reset meanwhile, or another fold adopted first.
        @world.replace(:discovery_bundles, epoch, held) { fold.adopted(configured, spelled, held) }
        fold
      end

      # Issue #2282 — the base scope an editor query (hover, completion, signature help) probes with: the same
      # cross-file discovery seed the diagnostic publisher hands its `Runner` ({#discovery_seed_for}), so a constant
      # or method another file defines answers what `rigor check` would. The seed fold reads the buffer through a
      # {Analysis::BufferBinding}, so `bytes` is staged in a tempfile for the call. An empty seed (no configured
      # files, or nothing discovered) leaves the bare single-file scope every query used before.
      def seeded_scope_for(path:, bytes:) = fold_view_for(path: path, bytes: bytes).scope

      # #143 S2 — the fold view of one buffer: the seeded scope of {#seeded_scope_for}, and the fold it was seeded
      # from ({#discovery_fold_for}), whose bundles describe the same bytes the scope's tables do. One fold answers
      # both, so a reader of owners (the scope) and a reader of sites (the bundles) cannot see different projects.
      #
      # Issue #3634 — like {#world_token}, it first revalidates what the world was built from, so a request that
      # types without the position-index cache reads the project as it is now too.
      def fold_view_for(path:, bytes:)
        revalidate_world(@configuration)
        fold = Tempfile.create(["rigor-lsp-query-", ".rb"]) do |tmp|
          # Staged as the publisher stages them; the seed's job is to withhold the stale on-disk declarations of
          # this file, so an empty-bytes stage is not observable by design.
          tmp.write(bytes)
          tmp.flush
          discovery_fold_for(Analysis::BufferBinding.new(logical_path: path, physical_path: tmp.path))
        end
        view_of(fold)
      end

      # #4178 — {#fold_view_for} with no buffer: the fold of the configured files as they are on disk, for a reader
      # that asks about a name and not a place in one file.
      def disk_fold_view
        revalidate_world(@configuration)
        view_of(discovery_fold_for(nil))
      end

      # ADR-134 WD7 — the parse of an open buffer, shared by every request that reads `entry`: one parse per buffer
      # entry and target Ruby, dropped when the document closes or a change supersedes the entry.
      #
      # @param entry — the document's current {BufferTable::Entry}.
      # @return the `Prism::ParseResult` of `Prism.parse(entry.bytes, filepath: path, version: target_ruby)`.
      def parse_for(path, entry)
        settle_world_reset
        @positions.parse(path, entry, @configuration.target_ruby)
      end

      # ADR-134 WD7 — yields the {PositionIndex} of an open buffer: {#parse_for}'s parse, the seeded scope
      # ({#seeded_scope_for}) with the fold it was seeded from ({#fold_view_for}), and the `ScopeIndexer` index over
      # it. This is the one method a position provider reaches a scope index through. Inside a request scope the
      # index comes from the position-index cache, which serves it while {#world_token} and the buffer entry are the
      # ones it was built under and rebuilds it otherwise; typing done inside the block joins the entry's receipt,
      # which is why the index is yielded and not returned. Outside a request scope nothing is served or kept: the
      # index is built for the call, as before the cache.
      #
      # Call it only for a buffer whose parse has no errors.
      # @return the block's value.
      def with_scope_index(path, entry, &)
        configuration = @configuration
        token = world_token(configuration) if Cache::FileDigest.run?
        @positions.with_index(path, entry, target_ruby: configuration.target_ruby, token: token, &)
      end

      # ADR-134 WD7 — the {WorldToken}: what an uncached position request reads of the project now. Two reads answer
      # equal tokens when the environment and the project scan are the same objects and the configuration's content,
      # its `effects:` identity and every configured file's bytes are the same. The token does not say that an answer
      # kept under it is fresh: what a plugin read through `Plugin::IoBoundary` is in the position-index cache's
      # receipt, not here. A consumer that keeps an answer across requests compares tokens, holds its own record of
      # any other read, and does not assemble a key from a generation, a URI or a version.
      #
      # Read inside a request scope, the token is taken at the request's recording instant. Outside one it opens a
      # digest run for the read.
      #
      # Issue #3634 — reading the token first revalidates what the world was built from and the token does not carry
      # ({#revalidate_world}), so a token read after a signature file, a plugin's input or the set of configured
      # files moved is a token of the rebuilt world.
      def world_token(configuration = @configuration)
        revalidate_world(configuration)
        @world_watch.token(environment: environment, project_scan: project_scan, paths: discovery_paths,
                           configuration: configuration)
      end

      # Keeps the position-index cache's slots for `entries` (the buffer table's current entries) and drops the rest:
      # a closed document's, and one a change superseded. The server calls it on every open, change, save and close.
      def retain_positions(entries)
        settle_world_reset
        @positions.retain(entries)
      end

      # Issue #2728 — the discovery tables `rigor sig-gen` builds for a run over `path` ({SigGen::Generator}'s project
      # tables: the configured files, `path` among them), folded from this generation's bundles with the files on disk,
      # so the "write the inferred signature" action does not walk the project per request. Nil when `path` is not a
      # configured file: sig-gen adds it to the walk, and the generator then builds the tables itself.
      def project_tables_for(path)
        return nil unless discovery_real_paths.include?(Analysis::BufferBinding.real_path(path))

        # Issue #3712 — as {#discovery_fold_for}: a defective file contributes nothing.
        targeting_ruby do
          Protection::DiscoverySeed.tables_contained(paths: discovery_paths, bundles: discovery_bundles,
                                                     buffer: nil).first
        end
      end

      # Builds what {#discovery_seed_for} reads once per generation, so a fork batch's children inherit it instead
      # of each walking the project.
      def prepare_discovery_seed
        discovery_bundles
        discovery_real_paths
        nil
      end

      # Whole-project diagnostics for one save round (#246). The first call primes an in-process
      # {Analysis::IncrementalSession} — seeded from the on-disk snapshot a terminal
      # `rigor check --incremental` may have left, and otherwise from a full baseline; every later call is a
      # recheck against what changed on disk since.
      #
      # The session is never persisted. Its state lives as long as this context, which is what a long-running
      # server needs, and writing it would race exactly the way the read-only {#cache_store} exists to avoid.
      # Seeding is therefore one-directional: the terminal warms the server, not the reverse.
      #
      # Every round recomputes {Cache::IncrementalSnapshot.fingerprint} (the function the CLI's `--incremental`
      # keys its snapshot on — one input list) and compares it with the one the session was primed with. A
      # session's recheck only sees source-file digests, so an edit to a `pre_eval:` file, an auto-detected
      # `sig/*.rbs`, a lockfile or `.rigor.yml` would otherwise keep serving answers computed from the old
      # inputs until the server restarts (#1613). A change — including a fingerprint that newly cannot be
      # computed — drops the session and the world built from the old inputs and re-baselines, so the round equals
      # a cold run. The `effects:` identity rides along because `Configuration#to_h` omits `effects:`, so the
      # fingerprint alone does not move on an `effects:` edit. A fingerprint that was ALREADY uncomputable at
      # priming is not a change: that session keeps rechecking.
      # {#generation} is deliberately NOT bumped: the round that notices the change is itself computed from the
      # new inputs, and the publisher discards a round whose generation moved.
      #
      # Issue #3658 — the key compared is the one the world was built under ({WorldWatch.world_key}), not the one the
      # session was primed with: a position request can build the environment before the first round, and an input
      # edited between the two would otherwise be recorded as the inputs of an environment that never read it.
      #
      # Issue #3731 — the round primes the session it built itself and rechecks one an earlier round built: a session
      # built under an epoch a reset then moved is discarded ({WorldEpoch}), and the round builds and primes another.
      def project_diagnostics
        reload_configuration
        key = WorldWatch.world_key(@configuration)
        rebaseline_for(key)
        built = nil
        session = @world.member(:incremental_session) { built = build_incremental_session }
        return session.recheck.diagnostics unless session.equal?(built)

        snapshot = Cache::IncrementalSnapshot.new(root: @configuration.cache_path)
        diagnostics, = session.run_incremental(snapshot: snapshot, fingerprint: key.first, persist: false)
        diagnostics
      end

      # Issue #1700 — records the open buffers' text (absolute path => source) and rebuilds the environment
      # when it changes the {Environment::RequiredFeatures} set the current one was built with: a buffer that
      # gains or drops a `require "prime"` loads or unloads the vendored `prime` signatures. The server calls
      # it on every open, change, save and close; neither `didSave` nor a `.rb` edit reaches
      # `workspace/didChangeWatchedFiles`, which most clients send only for the files they were asked to watch.
      # The configured paths are read once per environment and only the buffers are re-scanned, so a keystroke
      # costs a substring test per open buffer. The environment and its features are read together (#3731).
      def note_buffers(sources)
        @buffer_sources = sources
        environment, features = @world.synchronize { [@environment, @environment_features] }
        invalidate! unless environment.nil? || required_features == features
      end

      # The required-feature set for the configured paths' files on disk, each open buffer read in place of its
      # file ({WorldWatch.required_features}).
      def required_features = WorldWatch.required_features(disk_feature_files, @buffer_sources, disk_sig_names)

      # Drops every cached collaborator and bumps the generation. The next reader rebuilds from scratch.
      # Triggered by `workspace/didChangeWatchedFiles` for project source files and by
      # `workspace/didChangeConfiguration`.
      def invalidate!
        @generation += 1
        reset_world
      end

      private

      # Drops the world unless it was built under `key` ({WorldWatch.world_key}), and holds `key` for what is built
      # from here on. `comparable: false` drops it whatever was held.
      def rebaseline_for(key, comparable: true)
        rebaseline unless comparable && held_world_key(key) == key
        held_world_key(key)
      end

      # Whether the held project scan read source text that moved, or may have, since. Plugins whose manifest declares
      # synthesized methods (ADR-16) have the scan read every configured file, and `dependencies.source_inference:`
      # has it read gem sources, which no check here sees. The configured files' digests are recorded on every call,
      # before anything is built, so a file written while the scan read it moves them at the next call.
      def sources_in_scan?
        previous = @source_digests
        @source_digests = @source_records.digests_at(discovery_paths)
        scan = @world.synchronize { @project_scan }
        return false if scan.nil?
        return true unless @configuration.dependencies.empty?

        !previous.equal?(@source_digests) && synthesizes_methods?(scan.plugin_registry)
      end

      def synthesizes_methods?(plugin_registry)
        plugin_registry.plugins.any? do |plugin|
          manifest = plugin.manifest
          !(manifest.heredoc_templates.empty? && manifest.trait_registries.empty? &&
            manifest.nested_class_templates.empty?)
        end
      end

      def view_of(fold)
        FoldView.new(scope: Protection::DiscoverySeed.seeded_scope(environment: environment, seed: fold.tables),
                     fold: fold)
      end

      # Drops what was built from the previous inputs, without touching {#generation}. Issue #3731 — the epoch moves
      # with the drop, under the lock builds install under, so a build still running from before it installs nothing
      # ({WorldEpoch}).
      #
      # ADR-134 WD7 — the position-index cache and the world watch belong to the thread that dispatches requests, and
      # this method also runs on the save round's thread ({#rebaseline}). It only moves the epoch; the dispatch thread
      # drops the indexes at its next entry ({#settle_world_reset}).
      #
      # `drop_store:` — a changed configuration may also move `cache_path`, so a save round's rebaseline drops the
      # store too, in the same advance: a build that read the old store between the epoch's move and the drop would
      # otherwise put the new world on it.
      def reset_world(drop_store: false)
        @world.advance do
          @environment = nil
          @environment_features = nil
          @disk_feature_files = nil
          @disk_sig_names = nil
          @signatures = nil
          @project_scan = nil
          @project_scanned_at = nil
          @discovery_paths = nil
          @discovery_real_paths = nil
          @discovery_bundles = nil
          # The session's per-file cache was computed against the old environment / project scan, so it cannot
          # outlive them. The next save round primes a fresh one.
          @incremental_session = nil
          @world_key = nil
          # Otherwise the store stays — it's content-addressed; a stale env build won't be served because the file
          # digest mixed into the cache key has changed.
          @cache_store = nil if drop_store
        end
      end

      # ADR-134 WD7 — applies a world reset to the position-index cache and the world watch: every index goes, with
      # the tokens that hold the old environment and project scan. Called on the dispatch thread only, from its
      # entries into the cache that a moved token does not already cover ({#parse_for}, {#retain_positions}); a
      # reset on another thread touches neither holder. {#with_scope_index} needs no call: a reset moves the token,
      # and the cache drops every index built under another.
      #
      # The cost is accepted: an idle server keeps the old world's indexes alive until its next buffer event or
      # position request.
      def settle_world_reset
        return unless @world.newly_moved?

        @positions.forget_indexes
        @world_watch.release
      end

      # A changed configuration may also move `cache_path`, so the store goes too (unlike {#invalidate!}).
      def rebaseline = reset_world(drop_store: true)

      # Issue #3634 (ADR-134, the F-4 falsifier of #3567) — drops the world when something it was built from, and
      # that {WorldToken} does not carry, moved on disk ({WorldWatch#inputs_fresh?}). The rebuilt environment and
      # project scan are new objects, so the token read next is a new token and every position index built under the
      # old one is rebuilt. No client notification is needed.
      #
      # Called on the dispatch thread, so the reset is settled here: left to the next entry into the cache
      # ({#settle_world_reset}), it would drop the index this request is about to build under the new world.
      def revalidate_world(configuration)
        held = @world.synchronize do
          [@discovery_paths, @environment, @signatures, @project_scan, @project_scanned_at]
        end
        return if @world_watch.inputs_fresh?(configuration, *held)

        reset_world
        settle_world_reset
      end

      # The stat records of the signature files are taken before the environment reads them, so a file written
      # while the environment was built reads as moved. They are published as one object with the environment they
      # belong to, and the revalidation believes the records only for that environment.
      #
      # Issue #3731 — the build answers the environment, its required features and its records, which are installed
      # together ({#install_environment}). The world key is taken first, so it names no input newer than one the
      # environment read.
      def build_environment
        held_world_key
        records = WorldWatch.signature_records(@configuration)
        # Issue #1700 — the features are the configured paths' files overlaid with the open buffers; {#note_buffers}
        # rebuilds the environment when an edit or a save changes the set.
        features = required_features
        environment = targeting_ruby do
          ProjectEnvironment.for_scan(@configuration, project_scan, cache_store, features)
        end
        [environment, features, [environment, records].freeze]
      end

      # Issue #3731 — installs what {#build_environment} built, under the world's lock ({WorldEpoch#member}). The
      # assignments are plain and `environment` is declared in `sig/`, so the field is typed and {#environment}'s
      # return renders.
      def install_environment(environment, features, signatures)
        @environment = environment
        @environment_features = features
        @signatures = signatures
      end

      # As {#install_environment}, for {#project_scan} and the instant its build started, which the revalidation
      # reads its plugins' rows against ({WorldWatch::Inputs#fresh?}).
      def install_project_scan(scan, scanned_at)
        @project_scan = scan
        @project_scanned_at = scanned_at
      end

      # Issue #3731 — each world field's reader and writer, for {WorldEpoch}: plain reads and assignments of this
      # context's instance variables, so a reset ({#reset_world}) clears the same fields a build installs.
      def world_fields
        { environment: [-> { @environment }, ->(built) { install_environment(*built) }],
          project_scan: [-> { @project_scan }, ->(built) { install_project_scan(*built) }],
          world_key: [-> { @world_key }, ->(key) { @world_key = key }],
          cache_store: [-> { @cache_store }, ->(store) { @cache_store = store }],
          discovery_paths: [-> { @discovery_paths }, ->(paths) { @discovery_paths = paths }],
          discovery_real_paths: [-> { @discovery_real_paths }, ->(paths) { @discovery_real_paths = paths }],
          discovery_bundles: [-> { @discovery_bundles }, ->(bundles) { @discovery_bundles = bundles }],
          disk_feature_files: [-> { @disk_feature_files }, ->(files) { @disk_feature_files = files }],
          disk_sig_names: [-> { @disk_sig_names }, ->(names) { @disk_sig_names = names }],
          incremental_session: [-> { @incremental_session }, ->(session) { @incremental_session = session }] }
      end

      # The key the current world was built under, taken now ({WorldWatch.world_key}) when it holds none yet.
      def held_world_key(key = nil) = @world.member(:world_key) { key || WorldWatch.world_key(@configuration) }

      # A load that raises (a half-typed `.rigor.yml`) keeps the previous configuration: the editor must not
      # lose its diagnostics to a transient parse error, and the next round retries.
      #
      # Issue #3731 — a configuration whose content moved ({WorldWatch.configuration_content}) drops the world and
      # moves its epoch here, whether or not a world key is held yet: a field built from the old configuration, or a
      # build still reading it, must not survive into the new one.
      def reload_configuration(already_loaded = nil)
        return unless (loaded = (already_loaded || @configuration_loader&.call)&.for_editor)

        previous = @announce_lock.synchronize { @configuration.tap { @configuration = loaded } }
      rescue StandardError
        nil
      else
        rebaseline unless WorldWatch.configuration_content(loaded) == WorldWatch.configuration_content(previous)
      end

      # The session shares this context's warm Environment, so a round does not rebuild the RBS universe. It
      # deliberately does NOT share the prebuilt ProjectScan: a round runs after a save, i.e. after the file
      # on disk moved, and the scan is what a changed file invalidates.
      def build_incremental_session
        Analysis::IncrementalSession.new(configuration: @configuration, environment: environment,
                                         cache_store: cache_store)
      end

      # The configured project files, expanded as `rigor check` expands its configured paths.
      def discovery_paths
        @world.member(:discovery_paths) { Analysis::PathExpansion.configured_files(@configuration).freeze }
      end

      def discovery_real_paths
        @world.member(:discovery_real_paths) { discovery_paths.map { Analysis::BufferBinding.real_path(it) }.freeze }
      end

      def discovery_bundles
        targeting_ruby { @world.member(:discovery_bundles) { Protection::DiscoverySeed.bundles(paths: discovery_paths) } }
      end

      # Issue #4123 — runs the block with the configured `target_ruby` as the version discovery parses with. These
      # builds also run on a publish's own thread, outside {Server#dispatch}'s target.
      def targeting_ruby(&) = Source::ProjectParse.with_target(@configuration.target_ruby, &)

      def disk_feature_files
        @world.member(:disk_feature_files) { keyed { Environment::RequiredFeatures.feature_files(@configuration) } }
      end

      def disk_sig_names = @world.member(:disk_sig_names) { keyed { WorldWatch.sig_names(@configuration) } }

      # Issue #3731 — the block's value, built once the world key is held: a scan that `note_buffers` asks for in a
      # world nothing else has built yet reads no input newer than the key, so an edit after it moves the key.
      def keyed(&) = held_world_key.then(&)

      def build_project_scan
        # Taken before a plugin reads anything, so no read is older than the instant says.
        scanned_at = Cache::FileDigest.recording_instant_ns
        held_world_key
        # Listed before the scan reads the files, so one added meanwhile is seen as a move of the listing.
        discovery_paths
        runner = Analysis::Runner.new(configuration: @configuration, cache_store: cache_store, collect_stats: false)
        [runner.prepare_project_scan, scanned_at]
      end
    end
  end
end
