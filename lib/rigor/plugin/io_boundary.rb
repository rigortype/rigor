# frozen_string_literal: true

require "digest"
require_relative "../typing_state"
require_relative "../analysis/dependency_recorder"

require_relative "access_denied_error"
require_relative "../rooted_glob"

module Rigor
  module Plugin
    # Analyzer-side helper plugins go through to read files and (eventually) reach the network. The boundary
    # enforces the active {TrustPolicy} and accumulates a {Cache::Descriptor} of every read so plugin
    # contributions stay invalidatable alongside their inputs.
    #
    # ADR-2 § "Plugin Trust and I/O Policy" is the binding contract. The boundary is **not** a sandbox: a
    # plugin that uses `File.read` directly bypasses everything here, and the ADR explicitly accepts that
    # trade-off. The discipline is: when plugin code goes through this surface, reads stay within the trust
    # scope and feed the cache descriptor; contributions built on top of out-of-scope reads will not
    # invalidate correctly.
    #
    # The surface:
    #
    # - `#read_file(path)` — validates against the policy, returns the file's contents, and adds a
    #   digest-keyed {Cache::Descriptor::FileEntry} to the boundary's accumulated descriptor. A read that
    #   fails because the path does not exist adds an ABSENCE row instead (ADR-45 WD1, #577), so a result
    #   computed on the file being missing invalidates once it appears.
    # - `#file?(path)` / `#directory?(path)` — the existence PROBE (ADR-45 WD1b, #613): the same answer
    #   `File.file?` / `File.directory?` gives, plus the existence row `#read_file` would have recorded.
    #   A plugin that gates its read or its glob on one of these shapes its result on the answer, so the
    #   answer is a dependency; probing through `File` directly leaves that dependency unrecorded and the
    #   warm run serves the pre-appearance result.
    # - `#list_directory(path)` — the directory-LISTING fingerprint (ADR-45 WD1c, #629): returns the
    #   directory's entry paths and records ONE {Cache::Descriptor::GlobEntry} for `path/*`, so any file
    #   added to or removed from the directory (and any content edit under it) invalidates. It is the row
    #   for a plugin that asks "which of these N candidate files exists here?" — rigor-actionpack tries
    #   nine template extensions per `render` call — where N per-path probe rows would put thousands of
    #   validations on every warm run and one listing row puts one per directory.
    # - `#list_directory_kinds(path)` — the KIND-aware listing (#1959): each entry with its `lstat` kind, and one
    #   `:kinds` row that moves when an entry appears, vanishes or changes kind under the same name.
    # - `#open_url(url)` — fetches the URL when the policy permits it (`network_policy: :allowlist` plus an
    #   `allowed_url_hosts` match) and raises {AccessDeniedError} otherwise. v0.1.2 ships the allowlist
    #   surface; the default project policy still has `network_policy: :disabled` so plugins that want network
    #   access opt in explicitly through `.rigor.yml`'s `plugins_io.network: allowlist` plus
    #   `plugins_io.allowed_url_hosts: [...]`. The HTTP fetch is GET-only over HTTPS, capped at
    #   {URL_TIMEOUT_SECONDS} wall time and {URL_MAX_BYTES} body size; non-2xx responses raise
    #   {AccessDeniedError} so plugin code doesn't have to rescue mid-build.
    # - `#cache_descriptor` — snapshots the accumulated entries into a fresh {Cache::Descriptor} for the
    #   contribution that built it. URL fetches contribute `ConfigEntry` rows keyed `"url:#{url}"` with the
    #   response body's SHA-256 so contributions invalidate when the remote document changes.
    # - `#replay(descriptor)` — records a {Cache::Descriptor}'s rows as though this boundary had observed
    #   them (#1558). A producer served from its own cache ran no block and read nothing, so
    #   {Plugin::Base#cache_for} replays the served entry's stored dependency rows here; the run-result
    #   descriptor and any enclosing producer's descriptor then carry the served value's inputs.
    class IoBoundary
      URL_TIMEOUT_SECONDS = 10
      URL_MAX_BYTES = 10_485_760 # 10 MiB

      ATTRIBUTION_KEY = :rigor_io_boundary_attribution
      private_constant :ATTRIBUTION_KEY

      # ADR-129 WD3 / #2814 — the attribution sink is a Resource: a `type_of` memo hit that served an answer without
      # re-running the plugin read would not append what the miss appended, so every {.attribute} refuses each open
      # capture. Its storage stays the thread variable above (ADR-129 WD5 shape 2); this slot declares its kind.
      SINK = TypingState.resource(
        :io_boundary_attribution,
        reason: "every plugin boundary read appends to the attributing sink, which a memo hit would not replay"
      )
      private_constant :SINK

      # ADR-45 WD2 (#1507) — runs the block with `sink` (an Array) receiving every file and listing row ANY
      # boundary records on this thread meanwhile, in addition to the boundary's own table, and returns the
      # block's value. `Analysis::Runner` wraps each file's analysis in one when it records dependencies, so the
      # `--incremental` session can keep the reads one file's analysis made beside that file's cached answer: a
      # later run that serves the answer without re-analysing the file still has to validate what it read.
      #
      # A thread variable rather than a fiber-local, so a read a plugin makes from inside an `Enumerator` still
      # lands in the sink. The boundary's own table is unchanged by it, including its first-existence-row-stands
      # rule: the sink records what each read observed. Only reads are credited: a value a plugin memoised reaches
      # later files without one, so the first file to trigger the read is the only one credited with it.
      #
      # The installing fiber's typing state rides with the sink, so a read from inside an `Enumerator` refuses the
      # captures open where the analysis runs, not only those of the `Enumerator`'s own fiber ({.attribute}).
      def self.attributing(sink)
        previous = Thread.current.thread_variable_get(ATTRIBUTION_KEY)
        Thread.current.thread_variable_set(ATTRIBUTION_KEY, [sink, TypingState.current].freeze)
        yield
      ensure
        Thread.current.thread_variable_set(ATTRIBUTION_KEY, previous)
      end

      # Records `entry` in the attributing sink, if one is installed, and touches {SINK} on the calling fiber's typing
      # state and on the installing fiber's (ADR-129 WD3, #2814).
      #
      # ADR-134 WD6 (#3200) — the row is also filed into every ADR-84 capture window open on either state
      # ({Analysis::DependencyRecorder.boundary_read}), sink or no sink, so an answer a window computed carries the
      # plugin reads it made, and a later hit hands them on as reads made where it is served
      # ({Analysis::DependencyRecorder.replay} calls this for each).
      def self.attribute(entry)
        state = TypingState.current
        state.touch(SINK)
        sink, owner = installed
        Analysis::DependencyRecorder.boundary_read(entry, state, owner)
        return nil if sink.nil?

        owner.touch(SINK)
        sink.push(entry)
        nil
      end

      # @return the sink {.attributing} installed on this thread and the typing state of the fiber that installed
      #   it, as a frozen pair, or nil when none is installed.
      def self.installed = Thread.current.thread_variable_get(ATTRIBUTION_KEY)

      attr_reader :policy, :plugin_id

      def initialize(policy:, plugin_id:, http_client: DefaultHttpClient.new)
        @policy = policy
        @plugin_id = plugin_id.to_s.dup.freeze
        @file_entries = {}
        @config_entries = {}
        @glob_entries = {}
        @http_client = http_client
        @mutex = Mutex.new
        @refusal_count = 0
        @first_refused_path = nil
      end

      # Issue #959 — `TrustPolicy#allow_read?` refuses a path purely by `File.absolute_path` comparison
      # (ADR-2's documented bound; no `File.realpath`), so a project rooted under a symlink (macOS'
      # `/tmp` → `/private/tmp` alias is the common case) can have every plugin read refused with no
      # visible cause: the boundary answered "not readable" and the plugin swallowed or surfaced only its
      # own generic error. `#refusal_summary` is the accumulated record `Analysis::Runner::DiagnosticAggregator`
      # reads once per run to surface ONE `:info` row per plugin that hit this, naming the count, the first
      # refused path, and the read root it fell outside (so the message can suggest the fix: `cd "$(pwd -P)"`
      # on a symlinked project root, or a `trust:` / `plugins_io.allowed_paths:` entry).
      #
      # @return `nil` when nothing was refused, else `{count:, first_path:, nearest_root:}` — `nearest_root`
      #   is the policy's first configured read root (the project root in the common case), named as the
      #   root a reader should compare the refused path against; it is a hint, not a claim that this
      #   specific root is the nearest by path distance.
      def refusal_summary
        @mutex.synchronize do
          return nil if @refusal_count.zero?

          { count: @refusal_count, first_path: @first_refused_path, nearest_root: @policy.allowed_read_roots.first }
        end
      end

      # Reads the file at `path` after validating it against the policy. Raises {AccessDeniedError} when the
      # path is outside every allowed read root. Records a `:stat` {Cache::Descriptor::FileEntry} so the
      # resulting cache slice invalidates on content change.
      #
      # ADR-45 WD1 (#577) — a read that fails because the path does NOT exist (`Errno::ENOENT`, or
      # `Errno::ENOTDIR` when a parent component is a regular file) is a deliberate existence probe: the
      # plugin asked for the file and shaped its answer on the file being absent (rigor-activerecord's
      # reduced mode on a missing `db/schema.rb`). That is a dependency too — "the analysis depended on X
      # being absent" — so the boundary records an ABSENCE row ({Cache::Descriptor::FileEntry.absent})
      # before re-raising, and every cache built on this boundary's descriptor (the run-result entry, the
      # plugin-producer entries) goes stale the moment the path comes into existence. Only the not-there
      # outcome is recorded: a path that exists but cannot be read (`EISDIR`, `EACCES`) is a failure the
      # plugin reports, not a probe of absence, and records nothing — as before.
      def read_file(path)
        absolute = File.absolute_path(path.to_s)
        unless @policy.allow_read?(absolute)
          record_refusal(absolute)
          raise AccessDeniedError.new(
            "plugin #{@plugin_id.inspect} cannot read #{absolute.inspect}: " \
            "path is outside the trusted-read scope",
            reason: :read_outside_scope,
            resource: absolute
          )
        end

        contents = begin
          File.binread(absolute)
        rescue Errno::ENOENT, Errno::ENOTDIR
          record_absence_entry(absolute)
          raise
        end
        record_file_entry(absolute, contents)
        contents
      end

      # ADR-45 WD1b (#613) — the existence probe. Returns exactly what `File.file?(path)` returns, and
      # records the answer as a {Cache::Descriptor::FileEntry} `:exists` row so a plugin that gates its read
      # on the probe carries the same dependency a plugin that just called {#read_file} carries.
      # `File.file?` in plugin code records nothing, which is how the #577 staleness class survived at every
      # `return nil unless File.file?(config)` gate: the miss shaped the result and left no edge for the
      # file's later appearance.
      #
      # @param path — project path; relative paths expand against the working directory
      # @return `File.file?`'s answer, unchanged
      def file?(path)
        probe(path) { |absolute| File.file?(absolute) }
      end

      # ADR-45 WD1b (#613) — {#file?} for directories: the answer `File.directory?` gives, plus the
      # existence row. The discovery shape (`next [] unless directory?(root)` before a `Dir.glob`) depends
      # on the root existing exactly as a config read depends on the config file existing.
      #
      # @param path — project path; relative paths expand against the working directory
      # @return `File.directory?`'s answer, unchanged
      def directory?(path)
        probe(path) { |absolute| File.directory?(absolute) }
      end

      # ADR-45 WD1c (#629) — the directory-listing fingerprint. Returns the paths `path` currently holds
      # (`[]` when it is not a directory), and records a single {Cache::Descriptor::GlobEntry} over
      # `path/*` so the recorded dependency is the directory's whole listing rather than one row per
      # name the caller went on to test. An addition, a removal, or an edit under the directory all move
      # the glob signature; a caller that answered "no such file" from the listing therefore invalidates
      # the moment the file appears.
      #
      # Why not N {#file?} probes: a caller like rigor-actionpack's template lookup tries an extension
      # family per candidate, so per-path rows scale with (renders × extensions × view roots) — thousands
      # of stat validations per warm run on a Rails-scale project — while the listing row scales with the
      # number of directories actually consulted. The listing row is also the STRICTLY stronger dependency
      # of the two: it covers names the caller never thought to probe.
      #
      # Recording, not the answer, is what the policy gates, exactly as in {#probe}: an out-of-scope
      # directory is listed truthfully and contributes no row.
      #
      # @param path — project directory; relative paths expand against the working directory
      # @return the absolute paths directly under `path` in `Dir.glob` order; empty when not a directory
      def list_directory(path)
        absolute = File.absolute_path(path.to_s)
        entries = RootedGlob.glob(absolute, "*")
        unless @policy.allow_read?(absolute)
          record_refusal(absolute)
          return entries
        end

        record_glob_entry(absolute, "*")
        entries
      end

      # Issue #1959 — the KIND-aware listing. Returns each entry directly under `path` with what it is, a symlink
      # not followed ({Cache::Descriptor::GlobEntry.lstat_kind}: `:file`, `:directory`, `:symlink` or `:other`, and
      # `:absent` for an entry that vanished between the listing and its `lstat`),
      # and records one `:kinds` {Cache::Descriptor::GlobEntry} over `path/*`. The row reads stale when an entry
      # appears, disappears, or keeps its name and changes kind; NOT when an entry's bytes or stat tuple move, nor
      # when anything below a subdirectory changes. It is the row for a walk that decides per top-level entry
      # whether to descend: rigor-ffi skips `vendor/` and does not follow a symlinked directory, so a file `gen`
      # replaced by a directory `gen/`, or a symlink replaced by a real directory, changes what it reads while
      # every name stays put. {#list_directory}'s `:stat` row leaves directories out, and {#glob}'s `:names` row
      # reads names alone.
      #
      # Like {#list_directory}, dot entries are not listed, and an out-of-policy directory is listed truthfully
      # and contributes no row.
      #
      # @param path — project directory; relative paths expand against the working directory
      # @return a Hash from each absolute entry path, in `Dir.glob` order, to its kind; empty when not a directory
      def list_directory_kinds(path)
        absolute = File.absolute_path(path.to_s)
        entries = RootedGlob.glob(absolute, "*").to_h { |entry| [entry, Cache::Descriptor::GlobEntry.lstat_kind(entry)] }
        unless @policy.allow_read?(absolute)
          record_refusal(absolute)
          return entries
        end

        record_glob_entry(absolute, "*", mode: :kinds)
        entries
      end

      # Issue #1652 — the MEMBERSHIP fingerprint of a `Dir.glob` pattern under `root`, `**` included. Returns the
      # matching paths and records one `:names` {Cache::Descriptor::GlobEntry} over `root` and `pattern`: the row
      # reads stale when a match appears or disappears, in a subdirectory created after the read too, and NOT
      # when a match's bytes or stat tuple move. A caller whose answer depends on a match's content MUST
      # {#read_file} each match it reads; that row carries the edit. A stat signature here would read stale on
      # every `touch`, checkout or restored CI cache, though the content the caller read is unchanged (#979's
      # reasoning). {#list_directory} keeps its `:stat` listing row.
      #
      # The pattern must stay under `root`, since the policy is checked against `root` alone: a `..` segment, a
      # brace (`{..,x}`) or a backslash escape (`.\\./`) raises {AccessDeniedError} (`:read_outside_scope`).
      # The last two are refused outright because `Dir.glob` can spell `..` with them. A leading `/` is read under
      # `root`, as the joined spelling always read it (`/lib/**/*.rb` is `root/lib/**/*.rb`). Out of policy, `root`
      # is globbed truthfully and contributes no row, as in {#list_directory}.
      #
      # `root` is read literally (#1959): {RootedGlob} escapes its glob metacharacters before the join, so a root
      # spelled `fx[1]` or a directory named `{..,zz}` neither matches a sibling nor leaves itself.
      # {#list_directory} lists the same way, and {Cache::Descriptor::GlobEntry} re-globs the row the same way.
      #
      # @param root — project directory; relative paths expand against the working directory
      # @param pattern — a `Dir.glob` pattern relative to `root`, such as `"ext/**/extconf.rb"`
      # @return the absolute matching paths in `Dir.glob` order
      def glob(root, pattern)
        absolute = File.absolute_path(root.to_s)
        pattern = pattern.to_s
        if pattern.match?(/[{\\]/) || pattern.split("/").include?("..")
          raise AccessDeniedError.new(
            "plugin #{@plugin_id.inspect} cannot glob #{pattern.inspect} under #{absolute.inspect}: " \
            "a `..` segment, a brace or a backslash can leave the root the trusted-read scope was checked against",
            reason: :read_outside_scope,
            resource: File.join(absolute, pattern)
          )
        end

        entries = RootedGlob.glob(absolute, pattern)
        unless @policy.allow_read?(absolute)
          record_refusal(absolute)
          return entries
        end

        record_glob_entry(absolute, pattern, mode: :names)
        entries
      end

      # Fetches the URL when the policy permits it. Returns the response body. Raises {AccessDeniedError} when
      # the policy is `:disabled`, the URL scheme is not `https`, the host is not on the allowlist, the
      # response is non-2xx, the body exceeds {URL_MAX_BYTES}, or the request times out
      # ({URL_TIMEOUT_SECONDS}). On success, records a `ConfigEntry` keyed `"url:#{url}"` with the body's
      # SHA-256 so the cache descriptor invalidates if the remote document changes.
      def open_url(url)
        url_string = url.to_s
        unless @policy.allow_url?(url_string)
          raise AccessDeniedError.new(
            "plugin #{@plugin_id.inspect} cannot open URL #{url.inspect}: " \
            "URL is not permitted by the active TrustPolicy " \
            "(network_policy=#{@policy.network_policy} allowed_url_hosts=#{@policy.allowed_url_hosts.inspect})",
            reason: :network_disabled,
            resource: url_string
          )
        end

        body = @http_client.get(url_string, timeout: URL_TIMEOUT_SECONDS, max_bytes: URL_MAX_BYTES)
        record_url_entry(url_string, body)
        body
      end

      # @return frozen snapshot of every file / URL the boundary has read so far.
      #   Calling this multiple times yields equal descriptors; subsequent reads expand the underlying record
      #   tables.
      def cache_descriptor
        files, configs, globs = @mutex.synchronize do
          [@file_entries.values.dup, @config_entries.values.dup, @glob_entries.values.dup]
        end
        Cache::Descriptor.new(files: files, configs: configs, globs: globs)
      end

      # #1558 — records every row of `descriptor` as though this boundary had observed it. The caller is
      # {Plugin::Base#cache_for}: a producer served from its own cache ran no block, so without the replay
      # the value's inputs reached neither the ADR-45 run-result descriptor nor the dependency descriptor of
      # a producer computing around it, and both went on validating fresh after those inputs changed.
      #
      # The rows are the ones a fresh hit just validated, so they describe the current filesystem, and they
      # are merged by the precedence the live recorders use. A content row (`:stat` / `:digest` / `:mtime`)
      # replaces an existence row for its path, as {#read_file} does after a probe. Any other collision
      # keeps the row already here: an existence row never displaces one, as in {#probe}, and between two
      # content rows or two glob rows for one slot the live row carries the newer stat tuple, which keeps
      # the next warm run on its stat fast path. The tables are keyed by path, glob slot and URL key, so
      # replaying the same descriptor twice adds nothing. Row order reaches no cache key, because
      # {Cache::Descriptor#to_canonical_hash} sorts every slot.
      #
      # The policy is not consulted: the rows were recorded under it when the entry was written, and replay
      # reads no file. A {Cache::Descriptor::GlobEntry} keeps its `mode`, which is part of its slot key.
      #
      # ADR-45 WD2 (#1507) — every replayed row is also handed to the {.attributing} sink, the ones a held row
      # wins over included, exactly as the live recorders hand over what each read observed: a producer first
      # asked while a file is analysed (rigor-actionpack's `:controller_index`, rigor-rails-i18n's
      # `:locale_index`) serves that file its inputs, and the `--incremental` slot must credit them to it. On a
      # miss the replayed descriptor is the whole boundary's ({Plugin::Base#producer_dependency_descriptor}), so
      # the file is also credited with rows other reads recorded; that over-credits, which only ever makes the
      # slot decline sooner.
      #
      # @param descriptor — a dependency descriptor; only its `files`, `configs` and `globs` slots are read,
      #   the only slots a boundary records
      def replay(descriptor)
        @mutex.synchronize do
          descriptor.files.each { |entry| replay_file_entry(entry) }
          descriptor.configs.each { |entry| @config_entries[entry.key] ||= entry }
          descriptor.globs.each { |entry| @glob_entries[entry.slot_key] ||= entry }
        end
        (descriptor.files + descriptor.globs).each { |entry| self.class.attribute(entry) }
        nil
      end

      private

      # The {#replay} precedence for one file row; the caller holds `@mutex`.
      def replay_file_entry(entry)
        current = @file_entries[entry.path]
        return if current && !(current.comparator == :exists && entry.comparator != :exists)

        @file_entries[entry.path] = entry
      end

      # ADR-45 WD1b (#613) — the shared body of {#file?} / {#directory?}.
      #
      # The probe answers TRUTHFULLY for every path, in or out of the trusted-read scope, and never raises:
      # it replaces a bare `File.file?` in plugin code, and a predicate that raised (or answered `false` for
      # an out-of-scope path that exists) would change what the converted plugin does rather than only what
      # it records. Existence is not content — ADR-2's boundary is not a sandbox, and the plugin could ask
      # `File` directly — so the policy governs RECORDING here, not the answer: an out-of-scope path
      # contributes no dependency row, exactly as an out-of-scope read contributes none.
      #
      # Three outcomes, mirroring {#read_file}'s bounds:
      #
      # - the probe found what it asked for → a PRESENCE row (`:exists` / `"true"`), stale once the path is
      #   gone;
      # - the probe found nothing at all → an ABSENCE row, stale once anything appears there;
      # - the path exists but is not what was asked for (a directory where a file was wanted, or the
      #   reverse) → NOTHING, the same bound `#read_file` pins for `EISDIR`: the probe observed neither a
      #   usable file nor an absence, and either row would misdescribe what the plugin saw.
      def probe(path)
        absolute = File.absolute_path(path.to_s)
        answer = yield(absolute)
        unless @policy.allow_read?(absolute)
          record_refusal(absolute)
          return answer
        end

        if answer
          record_presence_entry(absolute)
        elsif !File.exist?(absolute)
          record_absence_entry(absolute)
        end
        answer
      end

      def record_file_entry(path, contents)
        # ADR-87 WD1 — the boundary descriptor is validation-only (it never keys a cache), so a plugin-read
        # file rides the stat-then-digest `:stat` tier: a warm run stat-checks the (on a Rails monorepo,
        # 30k+ file) plugin-read set instead of re-hashing it. The digest is taken from the in-memory content
        # we just read; `FileEntry.stat` stats the same path to pack the tuple.
        digest = Digest::SHA256.hexdigest(contents)
        entry = Cache::Descriptor::FileEntry.stat(path: path, digest: digest)
        # A content row replaces an earlier existence row for the same path outright: the file appeared and
        # its bytes were consumed, and a content row validates existence as well as content.
        @mutex.synchronize { @file_entries[path] = entry }
        self.class.attribute(entry)
      end

      # ADR-45 WD1 (#577) — the absence row for a probed-but-missing path. A content row already recorded
      # for the same path is KEPT in preference: two outcomes for one path within one run mean the file
      # moved under the analysis, and of the two rows the content row is the one whose validation covers
      # both the content that was read and the file's existence — so it is the one that reads stale while
      # the file is gone. The reverse order (probed absent, then read once it appeared) is the content
      # row's replacement above.
      #
      # WD1b (#613) — the same `||=` also settles absence against PRESENCE: the FIRST existence row for a
      # path stands. Both orders are then conservative under a mid-run mutation, because the row that
      # stands describes the world the earlier decision was shaped on, and it reads stale the moment the
      # world stops matching it — a recompute, never a wrong hit.
      def record_absence_entry(path)
        entry = Cache::Descriptor::FileEntry.absent(path: path)
        @mutex.synchronize { @file_entries[path] ||= entry }
        self.class.attribute(entry)
      end

      # ADR-45 WD1b (#613) — the presence row: fresh while the probed path exists, stale once it is gone.
      # It is the weakest row the boundary records (a rename that keeps a file at the path leaves it fresh),
      # and it is the honest one for a probe that never read the bytes — a discovery root globbed for `.rb`
      # files, a config file whose mere existence switched a mode. Ranked under a content row, and under an
      # earlier existence row, by the `||=`/`=` split above.
      def record_presence_entry(path)
        entry = Cache::Descriptor::FileEntry.present(path: path)
        @mutex.synchronize { @file_entries[path] ||= entry }
        self.class.attribute(entry)
      end

      # ADR-45 WD1c (#629) — the listing row for {#list_directory} (and the `:names` row for {#glob} and the
      # `:kinds` row for {#list_directory_kinds}), deduplicated per (root, pattern, mode) slot.
      # Recomputed on each call rather than `||=`d, so a directory listed again after a mid-run mutation
      # carries the signature of the state the LAST reader saw.
      def record_glob_entry(root, pattern, mode: :stat)
        entry = Cache::Descriptor::GlobEntry.compute(root: root, pattern: pattern, mode: mode)
        @mutex.synchronize { @glob_entries[entry.slot_key] = entry }
        self.class.attribute(entry)
      end

      # Issue #959 — records that `path` fell outside every {TrustPolicy} read root, for {#refusal_summary}.
      # Only the count and the FIRST path are kept (never the full list): the diagnostic reports one row per
      # plugin regardless of how many paths it tried, so a plugin that walks a whole out-of-scope subtree
      # costs one comparison per call here, not an unbounded accumulation.
      def record_refusal(path)
        @mutex.synchronize do
          @refusal_count += 1
          @first_refused_path ||= path
        end
      end

      def record_url_entry(url, body)
        digest = Digest::SHA256.hexdigest(body)
        key = "url:#{url}"
        entry = Cache::Descriptor::ConfigEntry.new(key: key, value_hash: digest)
        @mutex.synchronize { @config_entries[key] = entry }
      end
    end

    # Default HTTP client wrapping `Net::HTTP`. Wraps a single `GET` over HTTPS. Specs inject a fake client
    # that conforms to the same `#get(url, timeout:, max_bytes:)` shape so the tests don't require network
    # access.
    class DefaultHttpClient
      def get(url, timeout:, max_bytes:)
        require "net/http"
        require "uri"

        uri = URI.parse(url)
        body = +""
        Net::HTTP.start(uri.host, uri.port, use_ssl: true,
                                            open_timeout: timeout,
                                            read_timeout: timeout) do |http|
          http.request_get(uri.request_uri) do |response|
            unless response.is_a?(Net::HTTPSuccess)
              raise Plugin::AccessDeniedError.new(
                "URL #{url.inspect} returned non-success status #{response.code}",
                reason: :url_fetch_failed,
                resource: url
              )
            end
            response.read_body do |chunk|
              body << chunk
              if body.bytesize > max_bytes
                raise Plugin::AccessDeniedError.new(
                  "URL #{url.inspect} body exceeds #{max_bytes} bytes",
                  reason: :url_body_too_large,
                  resource: url
                )
              end
            end
          end
        end
        body
      end
    end
  end
end
