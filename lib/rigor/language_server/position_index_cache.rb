# frozen_string_literal: true

require "prism"

require_relative "../cache/descriptor"
require_relative "../cache/file_digest"
require_relative "../effects/identity"
require_relative "../inference/scope_indexer"
require_relative "../plugin/io_boundary"
require_relative "../rooted_glob"
require_relative "../environment"
require_relative "../analysis/path_expansion"
require_relative "../analysis/runner/dependency_rows"

module Rigor
  module LanguageServer
    # ADR-134 WD7 — the world a position request types against, as one comparable value: the tier-1 ("stat")
    # comparable of the position-index cache, exported so that no consumer assembles a key of its own.
    #
    # A token is what an uncached request reads now, under ADR-87's stat premise: the `Environment` and project scan
    # objects (the RBS universe, the plugin surface and the dependency-source index are rebuilt whole, so identity is
    # their comparison), the configuration's content with its `effects:` identity, and the bytes at every configured
    # path, in fold order. Two tokens are equal when those are the same, and that is all a token says. It is not a
    # freshness check for an answer: a file a plugin read while a position was typed is not in the token, and the
    # cache holds those reads in each slot's receipt ({PositionIndexCache}). It says nothing about an open buffer
    # either: a buffer is compared by its entry's identity, and an unsaved buffer other than the request's own is
    # not an input of a request (ADR-124 WD2).
    #
    # A token is read from {ProjectContext#world_token}; it is never built by a consumer, and a consumer compares
    # tokens with `==` and reads no member.
    class WorldToken
      def initialize(environment:, project_scan:, configuration:, files:)
        @environment = environment
        @project_scan = project_scan
        @configuration = configuration
        @files = files
        freeze
      end

      def ==(other)
        return true if equal?(other)

        other.is_a?(WorldToken) && environment.equal?(other.environment) &&
          project_scan.equal?(other.project_scan) && configuration == other.configuration &&
          files == other.files && files.keys == other.files.keys
      end
      alias eql? ==

      def hash
        [environment.object_id, project_scan.object_id, configuration, files].hash
      end

      protected

      # `files` is the path each configured file was read at, in fold order, mapped to its content digest (nil for a
      # file that could not be read). No member is readable from outside: a token is compared, never taken apart
      # into a key.
      attr_reader :environment, :project_scan, :configuration, :files
    end

    # ADR-134 WD7, tier 1 — produces the {WorldToken}. It keeps one ADR-87 stat record per configured path
    # ({Cache::FileDigest.stat_record}) and revalidates each on every read: an unmoved, settled tuple costs one
    # `File::Stat`; a moved or racy one re-hashes that file; `cache.validation: digest` hashes every file. Until the
    # coarse-timestamp exposure is fixed where it lives (#1586), every file is also hashed while each recorded mtime
    # is a whole second, which is what a filesystem that cannot order a write against the recording instant records.
    #
    # The records are taken inside a {Cache::FileDigest} run, whose recording instant is the request's start, so a
    # write that lands after a file was digested leaves a racy record. Called outside one, {#token} opens a run for
    # the read.
    #
    # Issue #3634 — it also answers whether what the world was built from, and the token does not carry, still
    # stands ({#inputs_fresh?}): the token compares the environment and the project scan by identity, so
    # {ProjectContext} asks before it reads the token and rebuilds both when the answer is no.
    class WorldWatch
      # The stat records of one list of files, under the rules above.
      class Records
        # @param held — the records to start from ({WorldWatch.signature_records}); nil for none.
        def initialize(held = nil)
          @records = held ? held.dup : {}
          @paths = held&.keys
          @hash_all = held ? whole_seconds? : false
          @digests = held && digests_of(@paths)
        end

        # @return [Hash, nil] the digests the held records name, by path; nil before the first {#digests_at}
        #   of a set that started empty.
        attr_reader :digests

        # Revalidates the record of each of `paths`, in order.
        #
        # @return the content digest at each path (nil for a file that cannot be read), frozen: the previous
        #   object when the list and every digest are the ones it held.
        def digests_at(paths)
          listed = paths.equal?(@paths) || paths == @paths
          moved = @digests.nil? || !listed
          dirty = false
          paths.each do |path|
            known = @records.key?(path)
            previous = @records[path]
            record = revalidated(path, previous)
            next if known && record.equal?(previous)

            dirty = true
            moved ||= !known || digest_of(record) != digest_of(previous)
            @records[path] = record
          end
          settle(paths, listed) if dirty || !listed
          @digests = digests_of(paths) if moved
          @digests
        end

        private

        def digests_of(paths) = paths.to_h { |path| [path, digest_of(@records[path])] }.freeze

        def settle(paths, listed)
          unless listed
            @records = paths.to_h { |path| [path, @records[path]] }
            @paths = paths
          end
          @hash_all = whole_seconds?
        end

        def whole_seconds?
          @records.each_value.all? { |record| record.nil? || Cache::FileDigest.record_whole_second?(record) }
        end

        # The record to hold for `path` from now on; nil while the file cannot be read.
        def revalidated(path, previous)
          if previous
            kept = @hash_all ? rehashed(path, previous) : Cache::FileDigest.revalidated_record(path, previous)
            return kept if kept
          end
          WorldWatch.record_of(path)
        end

        def rehashed(path, record)
          record if Cache::FileDigest.hexdigest(path) == Cache::FileDigest.record_digest(record)
        end

        def digest_of(record)
          Cache::FileDigest.record_digest(record) if record
        end
      end
      private_constant :Records

      # The stat record of each of the project's signature files ({.signature_files}) as the files are now, for a
      # holder that builds an environment from them afterwards and hands the records to {#inputs_fresh?}. Callable
      # from any thread. Inside a {Cache::FileDigest} run the recording instant is the run's start; outside one a
      # run is opened, so the instant precedes every read.
      #
      # @return a frozen Hash of path to record, nil for a file that cannot be read, in listing order.
      def self.signature_records(configuration)
        unless Cache::FileDigest.run?
          return Cache::FileDigest.with_run(strict: configuration.cache_validation_strict?) do
            signature_records(configuration)
          end
        end

        signature_files(configuration).to_h { |path| [path, record_of(path)] }.freeze
      end

      def self.record_of(path)
        Cache::FileDigest.stat_record(path, Cache::FileDigest.hexdigest(path))
      rescue SystemCallError
        nil
      end

      def initialize
        @files = Records.new
        @signatures = nil
        @signature_records = nil
        @signature_digests = nil
        @asked_at = nil
        @configuration = nil
        @configuration_content = nil
        @token = nil
      end

      # @param paths — the configured files, in fold order.
      # @return the current token: the previous token object when nothing moved.
      def token(environment:, project_scan:, paths:, configuration:)
        unless Cache::FileDigest.run?
          return Cache::FileDigest.with_run(strict: configuration.cache_validation_strict?) do
            token(environment: environment, project_scan: project_scan, paths: paths, configuration: configuration)
          end
        end

        candidate = WorldToken.new(environment: environment, project_scan: project_scan,
                                   configuration: configuration_content(configuration),
                                   files: @files.digests_at(paths))
        @token = candidate == @token ? @token : candidate
      end

      # The project's own signature files: every `.rbs` under a signature root that is a directory, and a root that
      # is a file as it is spelled. A root that does not exist lists nothing, and is seen once it lists a file.
      def self.signature_files(configuration)
        Environment.project_signature_root_candidates(configuration.signature_paths).flat_map do |root|
          File.file?(root) ? [root.to_s] : RootedGlob.glob(root, "**/*.rbs")
        end
      end

      # Issue #3634 (ADR-134, the F-4 falsifier of #3567) — whether the inputs of a built world that no token member
      # carries are the ones on disk now. Each argument but the configuration is the part of the world as it is
      # held, nil for a part not built yet, which is not checked: it will read the files as they are.
      #
      # - `paths`, the configured files as they were listed: re-listed, so a file added under a configured path, or
      #   removed from one, is seen.
      # - `signatures`, the records of the project's signature files (`signatures_fresh?`): edited, added or removed.
      # - `project_scan`, for every file a loaded plugin read, probed or listed through its {Plugin::IoBoundary}:
      #   the boundaries' own rows, validated as `rigor check` validates them ({Cache::Descriptor#fresh?}).
      #
      # An answer of true costs a listing per configured root, signature root and plugin-listed glob, and a
      # `File::Stat` per signature file and plugin-read file. It is asked once per {Cache::FileDigest} run, under
      # the run's premise that the filesystem is stable: a second question in the same run answers true without
      # looking. Outside a run it opens one for the question. Called from the dispatch thread.
      def inputs_fresh?(configuration, paths, signatures, project_scan)
        unless Cache::FileDigest.run?
          return Cache::FileDigest.with_run(strict: configuration.cache_validation_strict?) do
            inputs_fresh?(configuration, paths, signatures, project_scan)
          end
        end

        instant = Cache::FileDigest.recording_instant_ns
        return true if @asked_at == instant

        @asked_at = instant
        return false if paths && paths != Analysis::PathExpansion.configured_files(configuration)
        return false if signatures && !signatures_fresh?(signatures, self.class.signature_files(configuration))

        plugins = project_scan&.plugin_registry&.plugins
        plugins.nil? || plugin_rows_fresh?(plugins)
      end

      # Lets go of the last token, which holds the environment and the project scan it was read under. The stat
      # records stay: they describe files, not a world. Called from the dispatch thread, as {#token} is.
      def release
        @token = nil
      end

      private

      # Plugins read the same files and list the same directories as one another, so each distinct row is
      # validated once.
      def plugin_rows_fresh?(plugins)
        rows = Analysis::Runner::DependencyRows.plugin_boundary_rows(plugins)
        Cache::Descriptor.new(files: rows.files.uniq, globs: rows.globs.uniq).fresh?
      end

      # Whether the signature files an environment was built from are the ones on disk now: `paths` (the signature
      # files listed now) is the list `records` holds, and every file still has the bytes its record names.
      # `records` is what {.signature_records} answered before the environment read the files; it is compared by
      # identity, and the watch revalidates its own copy, so an answer of true costs one `File::Stat` per settled file.
      def signatures_fresh?(records, paths)
        unless records.equal?(@signature_records)
          @signature_records = records
          @signatures = Records.new(records)
          @signature_digests = @signatures.digests
        end
        @signatures.digests_at(paths).equal?(@signature_digests)
      end

      # The configuration's content and its `effects:` identity, which `Configuration#to_h` leaves out. Computed once
      # per configuration object; a reload that changes nothing keeps the previous value's object.
      def configuration_content(configuration)
        return @configuration_content if @configuration.equal?(configuration)

        content = [configuration.to_h, Effects::Identity.digest(configuration: configuration),
                   configuration.effects_mode].freeze
        @configuration = configuration
        @configuration_content = content == @configuration_content ? @configuration_content : content
      end
    end

    # What a position request reads of one buffer: its parse, the seeded scope its nodes were typed from, and the
    # node-to-scope index.
    PositionIndex = Data.define(:parse_result, :scope, :index)

    # ADR-134 WD7 — the language server's position-index cache: one slot per open document, holding the parse of
    # the document's current buffer and, once a request asked for it, the scope index with its receipt.
    #
    # A slot is found by the buffer entry's identity ({BufferTable} makes a new entry for every change), so no key is
    # assembled from a URI and a version. Its index is served when the {WorldToken} it was built under equals the
    # current one and every external row of its receipt is fresh — tier 1; anything else rebuilds it. The receipt is
    # coarse: the token stands for every project input, and the rows are the plugin reads made through
    # {Plugin::IoBoundary} while the index was built and while any later request typed against it.
    #
    # The cache holds no run of its own. It is consulted from the thread that dispatches requests, inside the
    # request's scope, and from no other.
    class PositionIndexCache
      # The most documents a server holds a slot for; the least recently used goes first.
      MAX_ENTRIES = 8

      Slot = Struct.new(:buffer, :target_ruby, :parse_result, :token, :position, :reads, :receipt, :receipt_size)
      private_constant :Slot

      # @param seeded_scope — `seeded_scope.call(path:, bytes:)` answers the scope a buffer's nodes are typed from
      #   ({ProjectContext#seeded_scope_for}).
      def initialize(seeded_scope:)
        @seeded_scope = seeded_scope
        @slots = {}
        @world = nil
      end

      # @return the number of documents a slot is held for.
      def size = @slots.size

      # @param buffer — the document's current {BufferTable::Entry}.
      # @return the `Prism::ParseResult` of `buffer`'s bytes for `target_ruby`, parsed once per buffer entry.
      def parse(path, buffer, target_ruby)
        slot_for(path, buffer, target_ruby).parse_result
      end

      # Yields the {PositionIndex} of `buffer` under `token`, building it only when the slot holds none that tier 1
      # still serves. Plugin reads made by the build and by the block join the receipt.
      #
      # @param token — the current {WorldToken}; nil outside a request scope, where the index is built for the call
      #   and nothing is served or kept.
      # @return the block's value.
      def with_index(path, buffer, target_ruby:, token:)
        slot = slot_for(path, buffer, target_ruby)
        return yield(build(path, slot)) if token.nil?

        forget_other_worlds(token)
        reads = []
        Plugin::IoBoundary.attributing(reads) do
          yield(served(slot, token) || rebuilt(path, slot, token))
        end
      ensure
        note_reads(slot, reads) if slot && reads && !reads.empty?
      end

      # Drops every index and keeps the parses: the world the indexes were typed under is gone, and an index keeps
      # that world's environment and project scan alive. A parse reads the buffer alone. Like every method here it is
      # called from the dispatch thread only: a reset on another thread is applied by
      # {ProjectContext#settle_world_reset}.
      def forget_indexes
        @world = nil
        @slots.each_value { |slot| drop_index(slot) }
        nil
      end

      # Drops every slot whose buffer entry is not among `buffers`: a document that was closed, or whose buffer a
      # change superseded.
      def retain(buffers)
        live = buffers.to_h { |buffer| [buffer.uri, buffer] }
        @slots.keep_if { |uri, slot| slot.buffer.equal?(live[uri]) }
        nil
      end

      private

      # The receipt holds one row per file and comparator, or per listing: the earliest. Every request is its own
      # run, so a `:stat` row for an unmoved file differs from the last request's by its recording instant alone,
      # and the earliest row is the one that describes the bytes the index was built from and goes stale first.
      def note_reads(slot, reads)
        held = slot.reads
        reads.each { |row| held[row_slot(row)] ||= row }
      end

      def row_slot(row)
        row.is_a?(Cache::Descriptor::GlobEntry) ? row.slot_key : [row.path, row.comparator]
      end

      def slot_for(path, buffer, target_ruby)
        slot = @slots.delete(buffer.uri)
        unless slot && slot.buffer.equal?(buffer) && slot.target_ruby == target_ruby
          parse_result = Prism.parse(buffer.bytes, filepath: path, version: target_ruby)
          slot = Slot.new(buffer, target_ruby, parse_result, nil, nil, {})
        end
        @slots[buffer.uri] = slot
        @slots.shift while @slots.size > MAX_ENTRIES
        slot
      end

      # {#forget_other_worlds} has already dropped an index built under another token, so the token comparison here
      # is a guard no spec separates from it: it holds if a slot is ever written outside {#rebuilt}.
      def served(slot, token)
        position = slot.position
        position if position && slot.token == token && receipt_fresh?(slot)
      end

      # The receipt's rows as one descriptor, rebuilt when a request added a row (rows are added, never replaced).
      def receipt_fresh?(slot)
        reads = slot.reads
        return true if reads.empty?

        unless slot.receipt_size == reads.size
          globs, files = reads.values.partition { |row| row.is_a?(Cache::Descriptor::GlobEntry) }
          slot.receipt = Cache::Descriptor.new(files: files, globs: globs)
          slot.receipt_size = reads.size
        end
        slot.receipt.fresh?
      end

      def rebuilt(path, slot, token)
        drop_index(slot)
        slot.token = token
        slot.position = build(path, slot)
      end

      def build(path, slot)
        parse_result = slot.parse_result
        scope = @seeded_scope.call(path: path, bytes: slot.buffer.bytes)
        index = Inference::ScopeIndexer.index(parse_result.value, default_scope: scope)
        PositionIndex.new(parse_result: parse_result, scope: scope, index: index)
      end

      # An index built under a world that has since moved keeps that world's environment alive, so the first request
      # under a new token drops every such index. The parses stay: a parse reads the buffer alone.
      def forget_other_worlds(token)
        return if token.equal?(@world)

        @world = token
        @slots.each_value { |slot| drop_index(slot) unless slot.position.nil? || slot.token == token }
      end

      # The index goes with its receipt: the rows describe what that index read.
      def drop_index(slot)
        slot.position = nil
        slot.token = nil
        slot.reads = {}
        slot.receipt = nil
        slot.receipt_size = nil
      end
    end
  end
end
