# frozen_string_literal: true

require_relative "memo_audit"
require_relative "analysis/dependency_recorder"
require_relative "scope/discovery_index"
require_relative "scope/discovery_view"
require_relative "scope/world_registry"

module Rigor
  # ADR-134 slice S2 — the read audit: the barrier that records which entries of the cross-file discovery tables a
  # file's analysis read, beside the ADR-46 dependency edges the same analysis filed, so the two can be compared.
  #
  # Like {MemoAudit}, a switch for specs and tools (`RIGOR_READ_AUDIT=1` in the environment, read once at load, or
  # {enable!}). Off by default, and a default run pays nothing: the hooks below are prepended only by {install!},
  # which only {enable!} calls, so a process that never enables the audit runs the code it ran before this file
  # existed.
  #
  # With the audit on:
  #
  # - a {Scope::DiscoveryIndex} reader answers a {Scope::DiscoveryView} over its table, for every member the
  #   {Scope::WorldRegistry} does not list as read off the analysed file's own parse. The view files a **row** per
  #   read into the open {Window};
  # - `Analysis::DependencyRecorder.record_for` opens a {Window} for its consumer and closes it with the recorder's
  #   own `Record`, so a window holds what was read and what was filed;
  # - the recorder's filings note their site, a replayed read set is remembered, and each memo miss
  #   (`MemoAudit.key_audit`) and each `DependencyRecorder.capture` counts the rows read while it computed.
  #
  # The audit records and compares. It seals nothing and changes no answer: a view answers every message its table
  # answers. `ReadAudit::Report` turns a {Log} into the census.
  #
  # The log is one per process and is not synchronised, so an audited run is sequential (`--workers 0`).
  module ReadAudit
    # One consumer's reads and filings. `rows` is `{member => {key => {inner => site}}}`, where a row with no inner
    # key is held under {NO_INNER}; a site is a `"path:line"` String, or `true` when sites are off.
    class Window
      attr_reader :consumer, :rows, :scans, :edge_sites, :name_sites, :replays
      attr_accessor :record

      def initialize(consumer)
        @consumer = consumer
        @rows = {}
        # `[member, method, site] => count` for the unpinned and `scan` reads.
        @scans = Hash.new(0)
        @edge_sites = {}
        @name_sites = {}
        @replays = {}.compare_by_identity
        @record = nil
      end

      # Every filed row as `[member, key, inner, site]`, `inner` nil for a row with none.
      def each_row
        return enum_for(:each_row) unless block_given?

        @rows.each do |member, by_key|
          by_key.each do |key, by_inner|
            by_inner.each { |inner, site| yield member, key, (inner.equal?(NO_INNER) ? nil : inner), site }
          end
        end
      end

      def row?(member, key, inner = nil)
        @rows.dig(member, key)&.key?(inner.nil? ? NO_INNER : inner) || false
      end
    end

    # What one audited stretch recorded: the windows by consumer, the reads made outside every window, and the
    # memo misses.
    class Log
      attr_reader :windows, :outside, :memo_misses, :sites

      def initialize(sites:)
        @sites = sites
        @windows = {}
        @outside = Window.new(nil)
        @stack = []
        # `label => [misses, misses that read a row, rows read, {member => rows}]`
        @memo_misses = Hash.new { |table, label| table[label] = [0, 0, 0, Hash.new(0)] }
        @memo_stack = []
      end

      def current = @stack.last || @outside

      def open(consumer)
        window = Window.new(consumer.to_s)
        @stack.push(window)
        yield window
      ensure
        @stack.pop
        @windows[window.consumer] = window
      end

      def memo(label)
        frame = [0, nil]
        @memo_stack.push(frame)
        yield
      ensure
        @memo_stack.pop
        stats = @memo_misses[label]
        stats[0] += 1
        if frame[0].positive?
          stats[1] += 1
          stats[2] += frame[0]
          frame[1].each { |member, count| stats[3][member] += count }
        end
      end

      def note_memo_read(member)
        @memo_stack.each do |frame|
          frame[0] += 1
          (frame[1] ||= Hash.new(0))[member] += 1
        end
      end
    end

    # The key a row with no inner key is held under in {Window#rows}.
    NO_INNER = :"<none>"

    # The members whose table a reader hands to a consumer that takes only a real `Set` or `Hash` (a C-level type
    # check no view can answer), each with that consumer. The audit gives such a member no view: a sealed view
    # would fail there, loudly, and logging mode must not. Every read of the member is filed as a whole-table read
    # instead, which is what the consumer makes of it. The list is part of the census: each entry is a reader to
    # convert before its member can be sealed.
    RAW_HANDOFFS = {
      discovered_global_write_census:
        "Set#subset?(seed) in ScopeIndexer::ProgramGlobals.union_write_census (the per-file build)"
    }.freeze

    # The files whose frames are never a reader's or a filer's site.
    PLUMBING = [__FILE__, File.expand_path("scope/discovery_view.rb", __dir__),
                File.expand_path("analysis/dependency_recorder.rb", __dir__),
                File.expand_path("memo_audit.rb", __dir__)].freeze

    @enabled = false
    @installed = false
    @log = nil
    @fault = nil
    @views = nil

    module_function

    def enabled? = @enabled

    # Turns the audit on for the process, installing its hooks on first use.
    def enable!
      install!
      @enabled = true
    end

    def disable! = (@enabled = false)

    # Runs the block with the audit on and a fresh {Log}, and answers the log. `sites: false` skips the reader
    # sites, which is all a spec that only counts rows needs.
    def audit(sites: true)
      previous = [@enabled, @log]
      enable!
      @log = Log.new(sites: sites)
      yield
      @log
    ensure
      @enabled, @log = previous
    end

    # Fault injection (ADR-134 I1): while the block runs, the views file no row for `member` (`:*` for every
    # member), as a view whose method lost its filing would. The report shows it as an edge no row explains
    # (`Report#unexplained_edges`) once no other member's row names the same file.
    def with_fault(member)
      previous = @fault
      @fault = member
      yield
    ensure
      @fault = previous
    end

    # The view of `table` as `member`, or `table` itself when it is not a table a view covers. One view per table
    # and member for as long as either is referenced, so a memo keyed on a table's identity behaves as it does on
    # the table.
    def view(member, table)
      return table unless table.is_a?(Hash) || table.is_a?(Set)
      return raw_handoff(member, table) if RAW_HANDOFFS.key?(member)

      views = (@views ||= ObjectSpace::WeakMap.new)
      family = views[table]
      views[table] = family = {} if family.nil?
      family[member] ||= Scope::DiscoveryView.new(member, table, self, family)
    end

    # A member no view covers yet: the table itself, with each read of it filed as a whole-table read at its site.
    def raw_handoff(member, table)
      file_scan(member, Scope::DiscoveryView::ALL, :raw_handoff, nil)
      table
    end

    # `table` without its view, for a table on its way into a `DiscoveryIndex`: a derived index holds tables, never
    # views, so nothing downstream (a seed, a bundle, a snapshot) can meet one.
    def unwrap(table)
      table = table.__table__ if Scope::DiscoveryView === table # rubocop:disable Style/CaseEquality
      return table unless table.is_a?(Hash) && table.each_value.any? { |value| bucket?(value) }

      rebuilt = table.transform_values { |value| bucket?(value) ? value.__table__ : value }
      rebuilt.compare_by_identity if table.compare_by_identity?
      table.frozen? ? rebuilt.freeze : rebuilt
    end

    def bucket?(value) = Scope::DiscoveryView::Bucket === value # rubocop:disable Style/CaseEquality

    # A view's row.
    def file(member, key, inner)
      log = @log
      return if log.nil? || faulted?(member)

      log.note_memo_read(member)
      by_inner = ((log.current.rows[member] ||= {})[key] ||= {})
      inner = NO_INNER if inner.nil?
      return if by_inner.key?(inner)

      by_inner[inner] = log.sites ? site : true
    end

    def faulted?(member)
      fault = @fault
      !fault.nil? && (fault == member || fault == :*)
    end

    # A whole-table read: the `scan` a reader names a site for, or an unpinned message.
    def file_scan(member, key, method, named_site)
      log = @log
      return if log.nil? || faulted?(member)

      log.note_memo_read(member)
      window = log.current
      ((window.rows[member] ||= {})[key] ||= {})[NO_INNER] ||= true
      window.scans[[member, method, named_site || (log.sites ? site : nil)]] += 1
    end

    # The nearest frame outside the audit, its views and the recorder: the reader, or the code that filed an edge.
    def site
      location = caller_locations(2, 8).find { |frame| !PLUMBING.include?(frame.path) }
      location ? "#{location.path}:#{location.lineno}" : nil
    end

    def window(consumer, &)
      log = @log
      return yield(nil) if log.nil?

      log.open(consumer, &)
    end

    def memo(label, &)
      log = @log
      log.nil? ? yield : log.memo(label, &)
    end

    def note_edge(path_line)
      log = @log
      return if log.nil? || !log.sites || path_line.nil?

      path = path_line.split(":", 2).first
      log.current.edge_sites[path] ||= site unless path.nil? || path.empty?
    end

    def note_names(entries)
      log = @log
      return if log.nil? || !log.sites

      sites = log.current.name_sites
      fresh = entries.reject { |entry| sites.key?(entry) }
      return if fresh.empty?

      here = site
      fresh.each { |entry| sites[entry] = here }
    end

    def note_replay(read_set)
      log = @log
      log.current.replays[read_set] = true unless log.nil?
    end

    # The log of the audit in progress, or nil.
    def log = @log

    # Prepends the hooks. Idempotent, and never undone: each hook asks {enabled?} first.
    def install!
      return if @installed

      @installed = true
      Scope::DiscoveryIndex.prepend(IndexHook)
      Analysis::DependencyRecorder.singleton_class.prepend(RecorderHook)
      MemoAudit.singleton_class.prepend(MemoHook)
    end

    # The {Scope::DiscoveryIndex} readers of the members a view covers, and `with`, which takes the views off again.
    module IndexHook
      Scope::WorldRegistry.viewed_members.each do |member|
        define_method(member) do
          table = super()
          ReadAudit.enabled? ? ReadAudit.view(member, table) : table
        end
      end

      def with(**changes)
        return super unless ReadAudit.enabled?

        super(**changes.transform_values { |table| ReadAudit.unwrap(table) })
      end
    end

    # `Analysis::DependencyRecorder`'s window and its filings.
    module RecorderHook
      def record_for(consumer)
        return super unless ReadAudit.enabled?

        record = nil
        ReadAudit.window(consumer) do |window|
          record = super
          window.record = record unless window.nil?
        end
        record
      end

      def capture
        return super unless ReadAudit.enabled?

        ReadAudit.memo(CAPTURE_LABEL) { super }
      end

      def replay(read_set)
        ReadAudit.note_replay(read_set) if ReadAudit.enabled?
        super
      end

      def read_site(path_line, symbol = nil)
        ReadAudit.note_edge(path_line) if ReadAudit.enabled?
        super
      end

      def read_name(kind, name)
        ReadAudit.note_names(["#{kind}:#{name}"]) if ReadAudit.enabled?
        super
      end

      def read_keys(keys)
        ReadAudit.note_names(keys) if ReadAudit.enabled?
        super
      end
    end

    # The label a `DependencyRecorder.capture` window is counted under: the ADR-84 return memo's miss and
    # `RbsDispatch`'s recording-mode memos open one.
    CAPTURE_LABEL = "dependency capture"

    # A memo's miss computation.
    module MemoHook
      def key_audit(label, declaration = nil, key = nil)
        return super unless ReadAudit.enabled?

        ReadAudit.memo(label) { super }
      end
    end

    if %w[1 true].include?(ENV["RIGOR_READ_AUDIT"].to_s.downcase)
      enable!
      @log = Log.new(sites: true)
    end
  end
end
