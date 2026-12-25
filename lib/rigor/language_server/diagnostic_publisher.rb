# frozen_string_literal: true

require "tempfile"

require_relative "uri"
require_relative "publish_batcher"
require_relative "line_index"
require_relative "config_warning_announcer"
require_relative "editor_settings"
require_relative "../analysis/runner"
require_relative "../analysis/buffer_binding"

module Rigor
  module LanguageServer
    # Converts buffer state into `textDocument/publishDiagnostics` notifications. Owns the Rigor
    # `Analysis::Runner` orchestration for the per-buffer single-file scope path that editor mode v1 already
    # supports — every `publish_for(uri)` call materialises a `BufferBinding` from the BufferTable entry, runs
    # the Runner, and pushes the resulting LSP `Diagnostic[]` through the writer.
    #
    # Debouncing is wired via an optional `Debouncer` injected at construction (delay defaults to 200ms
    # quiet-time); without a debouncer each call blocks synchronously (primarily for specs). When several
    # buffers' debounce timers elapse around the same moment, the `PublishBatcher` coalesces them into one
    # `#publish_many` round dispatched across the fork-based worker pool (issue #142) instead of N
    # independent, GVL-serialized `Runner` calls.
    class DiagnosticPublisher # rubocop:disable Metrics/ClassLength
      # Maps Rigor severity symbols to LSP DiagnosticSeverity
      # integers per spec § "Diagnostic":
      #   1 = Error, 2 = Warning, 3 = Information, 4 = Hint.
      SEVERITY_MAP = {
        error: 1,
        warning: 2,
        info: 3,
        hint: 4
      }.freeze

      # The single Debouncer key every save round shares (#246). Per-URI keys would let two saves start two
      # concurrent rounds; one key means a burst collapses into the last one.
      PROJECT_ROUND_KEY = :__rigor_project_round__

      # Issue #2726 — the editor settings `Server` hands over. Read at each publish, so a change applies to the next
      # one; the analysis never sees them.
      attr_writer :editor_settings

      # Issue #3493 — called with no arguments after each save round re-reads the configuration, on the round's thread
      # (`Server` asks the client to refresh its inlay hints when `.rigor.yml`'s `lsp.inlay_hints` moved). Nil calls
      # nothing.
      attr_writer :after_reload

      # @param debouncer —
      #   when present, `publish_for` schedules its work through
      #   the debouncer (cancels prior pending task for the same
      #   URI, fires after `debounce_seconds` quiet-time). Nil
      #   keeps the synchronous behaviour — primarily
      #   useful for specs.
      # @param debounce_seconds — quiet-time before the
      #   debounced publish fires. 0 with a debouncer means
      #   "schedule on next-tick" (still async); without a
      #   debouncer the value is unused.
      def initialize(writer:, buffer_table:, project_context:,
                     debouncer: nil, debounce_seconds: 0.2)
        @writer = writer
        @buffer_table = buffer_table
        @project_context = project_context
        @debouncer = debouncer
        @debounce_seconds = debounce_seconds
        @editor_settings = EditorSettings::DEFAULT
        @after_reload = nil
        @config_warning_announcer = ConfigWarningAnnouncer.new(writer: writer, project_context: project_context)
        @round_lock = Mutex.new
        # Issue #2728 — the buffer version each URI's diagnostics on screen were computed from, for the code actions.
        @published_versions = {}
        @versions_lock = Mutex.new
        @round_running = false
        @round_pending = false
        # Issue #142 — coalesces buffers whose OWN debounce timers elapse close together into one
        # `#publish_many` round instead of N independent GVL-serialized `Runner` calls. Separate from
        # `@round_lock` above, which single-flights the whole-project SAVE round; this single-flights the
        # per-buffer DIDCHANGE batch instead. See `PublishBatcher` for the coalescing mechanics.
        @batcher = PublishBatcher.new(
          on_batch: ->(uris) { publish_many(uris) },
          on_error: ->(e) { warn "DiagnosticPublisher batch round: #{e.class}: #{e.message}" }
        )
      end

      # Run analysis for the buffer at `uri` (looked up in the BufferTable) and push a
      # `textDocument/publishDiagnostics` notification. No-op when the URI isn't a `file://` form or the
      # buffer isn't currently open. When a Debouncer is wired, the analysis is scheduled async per the
      # configured `debounce_seconds` and joins the batch coalescing layer (`PublishBatcher`) once its own
      # quiet-time elapses; otherwise it runs inline (primarily for specs).
      def publish_for(uri)
        path = Uri.to_path(uri)
        return if path.nil?

        if @debouncer
          @debouncer.schedule(uri, delay: @debounce_seconds) { @batcher.enqueue(uri) }
        else
          run_and_notify(uri, path)
        end
      end

      # Issue #142 — publishes N dirty buffers' diagnostics through ONE dispatch across the fork-based
      # worker pool (`Analysis::Runner::BufferPoolDispatcher`) instead of N independent, GVL-serialized
      # `Runner` calls. Each URI's OWN `BufferBinding` (its logical path bound to its OWN editor tempfile)
      # travels with it, so a worker analyses that buffer's in-flight bytes — never the file as it sits on
      # disk — even when several buffers are dispatched in the same round.
      #
      # Degrades to `#run_and_notify`'s existing single-buffer path when only one URI is eligible after
      # filtering (a buffer closed mid-debounce-window is dropped; a desynchronised one publishes empty
      # immediately) — a lone edit takes exactly the path it takes today. The dispatcher itself degrades to
      # sequential in-process execution for any other precondition (see
      # `BufferPoolDispatcher#dispatchable?`), so a pool that cannot start never fails a publish, only slows
      # it back down to today's wall time.
      def publish_many(uris)
        eligible = uris.uniq.filter_map { |uri| eligible_job(uri) }
        return if eligible.empty?
        return run_and_notify(eligible.first.fetch(:uri), eligible.first.fetch(:path)) if eligible.size == 1

        publish_batch(eligible)
      end

      # Runs one whole-project save round and publishes to the publish set (#246), then re-publishes each dirty buffer
      # from its own bytes (ADR-124). Called from `didSave`.
      #
      # Analysis scope is the whole project; the PUBLISH SET is the open buffers that are not dirty, plus the
      # buffer that was just saved. A dirty buffer is excluded because only its own `didChange` analysis has
      # seen its bytes — publishing this round's on-disk answer for it would replace correct markers with
      # markers for a file the user has already changed.
      #
      # Scheduled through the same Debouncer the per-buffer path uses, under one project-wide key, so the
      # dispatcher never blocks on it.
      def publish_project(saved_uri)
        if @debouncer
          @debouncer.schedule(PROJECT_ROUND_KEY, delay: 0) { run_project_round(saved_uri) }
        else
          run_project_round(saved_uri)
        end
      end

      # Re-publishes every open buffer from its own bytes, each through {#publish_for}. Called after the project
      # context is invalidated (a watched file or the configuration changed): every marker on screen was computed
      # against the world that is gone, and since ADR-124 a buffer's markers read other files' declarations, so
      # they can move without the buffer itself changing.
      def republish_open = @buffer_table.uris.each { |uri| publish_for(uri) }

      # Publishes an EMPTY diagnostic array for `uri`. The LSP-spec idiom for "clear inline markers" — called
      # from `didClose` so clients drop stale highlights when the user closes a buffer.
      def publish_empty(uri)
        notify(uri, [])
      end

      # Issue #2231 — shows the configuration warnings the editor has not seen yet ({ConfigWarningAnnouncer}).
      def announce_config_warnings = @config_warning_announcer.announce

      # Issue #2728 — the buffer version the diagnostics last published for `uri` were computed from, or nil when the
      # last publish for it was not computed from a version the table held (cleared on close, desynchronised).
      # A suppression code action edits that version only: once the buffer has moved on, a diagnostic's line may no
      # longer be the line it names.
      def published_version(uri) = @versions_lock.synchronize { @published_versions[uri] }

      # Cancels every in-flight debounced task. Called from `Server#handle_shutdown` so pending publishes
      # don't fire against a closed STDOUT.
      def cancel_pending
        @debouncer&.cancel_all
      end

      private

      # Single-flight. The Debouncer only cancels a task that has not started, so without this two rounds
      # could run concurrently over one session's mutable state. A save that arrives mid-round sets the
      # pending flag instead of starting a second round, and the running one repeats once when it finishes —
      # so a burst of saves costs at most one extra round, and the last save is always accounted for.
      def run_project_round(saved_uri)
        return unless claim_round

        loop do
          execute_project_round(saved_uri)
          break unless consume_pending
        end
      end

      # True when this call owns the round. A save arriving while one is in flight records itself as pending
      # instead — the running round will pick it up.
      def claim_round
        @round_lock.synchronize do
          if @round_running
            @round_pending = true
            next false
          end

          @round_running = true
          true
        end
      end

      # True when a save arrived mid-round and the loop should run once more. Releases ownership otherwise.
      # `next`, not `break`: inside `Mutex#synchronize`'s block, `break` returns from the SYNCHRONIZE call, so
      # a `break` here would leave the caller's `loop` spinning forever.
      def consume_pending
        @round_lock.synchronize do
          next(@round_running = false) unless @round_pending

          @round_pending = false
          true
        end
      end

      # One round: analyse the project as it now stands on disk, then publish each target URI's slice.
      # The generation captured before the analysis is re-read after it — a `didChangeWatchedFiles` or a
      # configuration change during a long round invalidates the world these diagnostics describe, and
      # publishing them would put an answer about a superseded project on the user's screen.
      def execute_project_round(saved_uri)
        generation = @project_context.generation
        diagnostics = @project_context.project_diagnostics
        # The round re-read the configuration; the reload stands even if the result does not.
        announce_config_warnings
        after_reload
        return if generation != @project_context.generation

        by_path = diagnostics.group_by(&:path)
        publish_set(saved_uri).each do |uri|
          path = Uri.to_path(uri)
          next if path.nil?

          # The round read the file from disk, so its columns are converted against the disk bytes, decoded as the
          # client decoded them: the buffer it sent is its text of that file (only on-disk buffers are published here).
          client_text = @buffer_table[uri]&.bytes
          line_index = LineIndex.for_file(path, client_text: client_text) || LineIndex.new(client_text || "")
          notify(uri, (by_path[path] || []).filter_map { |diagnostic| to_lsp_diagnostic(diagnostic, path, line_index) },
                 version: @buffer_table[uri]&.version)
        end
        republish_dirty
      end

      # Issue #3493 — the callback runs on the round's thread, before the round publishes, so an exception it raises (a
      # client that closed its end of the pipe) is logged here instead of dropping the round's diagnostics.
      def after_reload
        @after_reload&.call
      rescue StandardError => e
        warn "DiagnosticPublisher after_reload raised #{e.class}: #{e.message}"
      end

      # The dirty buffers the round may not speak for, re-published from their own bytes (ADR-124). The save that
      # started the round may have moved a declaration a dirty buffer's markers read across files, and nothing
      # else re-analyses that buffer until its next change or save. Each goes through {#publish_for}, so the
      # debouncer and `PublishBatcher` order it against the buffer's own `didChange` publishes: a re-publish run
      # here, beside them, could land its older bytes' markers after a newer edit's.
      def republish_dirty = @buffer_table.uris.each { |uri| publish_for(uri) if @buffer_table.dirty?(uri) }

      # The URIs this round may speak for: every open buffer whose bytes are the ones on disk. The just-saved
      # URI qualifies by definition (the client wrote it), and is named explicitly so a client that sends
      # `didSave` without a preceding applied `didChange` still refreshes it.
      def publish_set(saved_uri) = ([saved_uri] + @buffer_table.uris).uniq.select { |uri| @buffer_table.on_disk?(uri) }

      def run_and_notify(uri, path)
        entry = @buffer_table[uri]
        # The buffer may have been closed during the debounce window — drop the publish; the empty
        # notification from didClose already cleared the markers.
        return if entry.nil?
        # An incremental change the table could not apply: the held text no longer matches the editor's, so
        # every span we could compute from it would be misplaced. Clear the markers and stay silent until a
        # full-text change or a re-open re-establishes the buffer.
        return notify(uri, []) if @buffer_table.desynchronized?(uri)

        diagnostics = run_analysis(path: path, bytes: entry.bytes)
        notify(uri, diagnostics, version: entry.version)
      end

      # @return `{ uri:, path:, bytes: }` when `uri` is eligible for the batch, or nil to
      #   exclude it. Mirrors `#run_and_notify`'s own guards: a buffer closed during the debounce window is
      #   dropped silently (its didClose empty publish already cleared the markers); a desynchronised buffer
      #   publishes an EMPTY set immediately (same as the single-buffer path) rather than joining the batch.
      def eligible_job(uri)
        entry = @buffer_table[uri]
        return nil if entry.nil?

        path = Uri.to_path(uri)
        return nil if path.nil?

        if @buffer_table.desynchronized?(uri)
          notify(uri, [])
          return nil
        end

        { uri: uri, path: path, bytes: entry.bytes, version: entry.version }
      end

      # Materialises one tempfile + `BufferBinding` per job, dispatches all of them through
      # `BufferPoolDispatcher#analyze` in ONE call, and publishes each job's own slice. `dispatcher.analyze`
      # returns diagnostics IN INPUT ORDER, so `jobs`/`bindings`/the result array stay index-aligned — the
      # parent absorbs worker results in this stable order, so two runs of the same dirty set publish
      # byte-identical results.
      def publish_batch(jobs)
        with_tempfiles(jobs) do |bound_jobs|
          bindings = bound_jobs.map { |job| job.fetch(:binding) }
          @project_context.prepare_discovery_seed
          dispatcher = Analysis::Runner::BufferPoolDispatcher.new(
            configuration: @project_context.configuration,
            cache_store: @project_context.cache_store,
            environment: @project_context.environment,
            prebuilt: @project_context.project_scan,
            discovery_seed_for: @project_context.method(:discovery_seed_for),
            workers: worker_count
          )
          diagnostics_per_binding = dispatcher.analyze(bindings)
          bound_jobs.each_with_index do |job, index|
            line_index = LineIndex.new(job.fetch(:bytes))
            diagnostics = diagnostics_per_binding.fetch(index, []).filter_map do |diagnostic|
              to_lsp_diagnostic(diagnostic, job.fetch(:path), line_index)
            end
            notify(job.fetch(:uri), diagnostics, version: job.fetch(:version))
          end
        end
      end

      # Worker-pool size, mirroring `rigor check`'s own precedence minus the CLI flag the LSP does not have:
      # env `RIGOR_RACTOR_WORKERS` (if set and non-empty) wins, else `.rigor.yml` `parallel.workers:` (0 —
      # sequential — by default). See `docs/design/20260517-language-server.md` § "Concurrency".
      def worker_count
        env_value = ENV.fetch("RIGOR_RACTOR_WORKERS", nil)
        return [Integer(env_value), 0].max if env_value && !env_value.empty?

        @project_context.configuration.parallel_workers
      end

      # Runs `Analysis::Runner` with a `BufferBinding` so the buffer bytes (instead of the on-disk file) drive
      # the parse. The `Rigor::Analysis::ProjectScan` cached on the ProjectContext is passed through
      # `prebuilt:` so plugin `#prepare`, the dependency-source walker, the synthetic-method /
      # project-patched scanners and (#1038) the template-unit transforms do not re-run per publish — the
      # last of those is an Erubi compile of every view for an ERB project. The snapshot rebuilds only when
      # `ProjectContext#invalidate!` fires (watched-file or configuration change). Returns the LSP-shaped
      # Diagnostic Array, ready to serialize into the notification's `params.diagnostics` field.
      def run_analysis(path:, bytes:)
        with_tempfile(bytes) do |tmp|
          binding = Analysis::BufferBinding.new(logical_path: path, physical_path: tmp.path)
          runner = Analysis::Runner.new(
            configuration: @project_context.configuration,
            cache_store: @project_context.cache_store,
            collect_stats: false,
            buffer: binding,
            prebuilt: @project_context.project_scan,
            discovery_seed: @project_context.discovery_seed_for(binding),
            environment: @project_context.environment
          )
          result = runner.run([path])
          line_index = LineIndex.new(bytes)
          result.diagnostics.filter_map { |diagnostic| to_lsp_diagnostic(diagnostic, path, line_index) }
        end
      end

      def with_tempfile(bytes)
        reclaiming_tempfiles do |tempfiles|
          tmp = buffer_tempfile(bytes, tempfiles)
          Thread.handle_interrupt(Object => :immediate) { yield tmp }
        end
      end

      # Runs the block, then unlinks every tempfile it put on the list. A publish runs on a debouncer thread, and the
      # server's exit kills it wherever it stands: a kill between the creation and the list, or inside the cleanup,
      # left the file behind (#4258). So a kill waits, except where the caller lets it in around the analysis.
      def reclaiming_tempfiles
        Thread.handle_interrupt(Object => :never) do
          tempfiles = []
          begin
            yield tempfiles
          ensure
            tempfiles.each(&:close!)
          end
        end
      end

      def buffer_tempfile(bytes, tempfiles)
        tmp = Tempfile.new(["rigor-lsp-buffer-", ".rb"])
        tempfiles << tmp
        tmp.write(bytes)
        tmp.flush
        tmp
      end

      # Plural form of `#with_tempfile` for `#publish_batch` — writes one tempfile per job up front, yields
      # each job Hash augmented with its own `binding:` (a `BufferBinding` pairing the job's logical path
      # with ITS OWN physical tempfile), and unlinks every tempfile afterward regardless of how the block
      # exits.
      def with_tempfiles(jobs)
        reclaiming_tempfiles do |tempfiles|
          bound_jobs = jobs.map do |job|
            tmp = buffer_tempfile(job.fetch(:bytes), tempfiles)
            binding = Analysis::BufferBinding.new(logical_path: job.fetch(:path), physical_path: tmp.path)
            job.merge(binding: binding)
          end
          Thread.handle_interrupt(Object => :immediate) { yield bound_jobs }
        end
      end

      # @return the LSP `Diagnostic` Hash, or nil to
      #   skip diagnostics outside the buffer's own path (e.g.
      #   `.rigor.yml`-anchored info diagnostics get filtered —
      #   they belong to the project, not the buffer).
      # @param line_index — a {LineIndex} over the text the analysis read (#2795).
      def to_lsp_diagnostic(diagnostic, buffer_path, line_index)
        return nil if diagnostic.path != buffer_path

        # Rigor uses 1-based line + 1-based byte column; LSP uses 0-based line + 0-based UTF-16 code unit. A
        # diagnostic is a point, so its range starts and ends there.
        line = (diagnostic.line - 1).clamp(0, Float::INFINITY).to_i
        character = line_index.character(line, (diagnostic.column - 1).clamp(0, Float::INFINITY).to_i)

        {
          range: {
            start: { line: line, character: character },
            end: { line: line, character: character }
          },
          severity: SEVERITY_MAP.fetch(diagnostic.severity, 3),
          # The qualified id (`plugin.<id>.<rule>` for a plugin's row), as every other output format prints it and as a
          # suppression marker must spell it (#2728).
          code: diagnostic.qualified_rule,
          source: "rigor",
          message: diagnostic.message
        }.compact
      end

      # Every publish passes here, so the minimum displayed severity (#2726) filters each one. A filter that drops
      # every diagnostic still publishes the empty list, which clears the markers already on screen.
      #
      # @param version — the buffer version the diagnostics were computed from (#2728); nil for a publish that clears.
      def notify(uri, diagnostics, version: nil)
        threshold = @editor_settings.severity_threshold
        shown = diagnostics.select { |diagnostic| diagnostic.fetch(:severity) <= threshold }
        # One section for the record and the write, so the version kept is the one of the publish the client saw last.
        @versions_lock.synchronize do
          version.nil? ? @published_versions.delete(uri) : @published_versions[uri] = version
          @writer.write(
            method: "textDocument/publishDiagnostics",
            params: { uri: uri, diagnostics: shown }
          )
        end
      end
    end
  end
end
