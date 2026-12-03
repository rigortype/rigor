# frozen_string_literal: true

require_relative "memo_audit"
require_relative "analysis/dependency_recorder"
require_relative "scope/discovery_index"
require_relative "scope/discovery_view"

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
  #   {Scope::DiscoveryIndex::WorldRegistry} does not list as read off the analysed file's own parse (a member in its
  #   `RAW_HANDOFFS` gets no view, and each read of it is filed as a whole-table read). The view files a **row** per
  #   read into the open {Window};
  # - `Analysis::DependencyRecorder.record_for` opens a {Window} for its consumer and closes it with the recorder's
  #   own `Record`, so a window holds what was read and what was filed;
  # - the recorder's positive filings note their site, a replayed read set is remembered, and each memo miss
  #   (`MemoAudit.key_audit`) and each `DependencyRecorder.capture` counts the rows read while it computed;
  # - the builder each `file_derived` part of the registry names (`by:`) runs in a {Log#span}, so a window also
  #   says which rows that builder filed ({Window#builder_rows}): the footprint harness reads them.
  #
  # The audit records and compares. It seals nothing and changes no answer: a view answers every message its table
  # answers. `ReadAudit::Report` turns a {Log} into the census.
  #
  # The log is one per process and is not synchronised, so an audited run is sequential (`--workers 0`).
  module ReadAudit
    # One consumer's reads and filings. `rows` is `{member => {key => {inner => site}}}`, where a row with no inner
    # key is held under {NO_INNER}; a site is a `"path:line"` String, or `true` when sites are off.
    class Window
      attr_reader :consumer, :rows, :scans, :edge_sites, :replays, :builder_rows, :records

      def initialize(consumer)
        @consumer = consumer
        @rows = {}
        # `[member, method, site] => count` for the unpinned and `scan` reads.
        @scans = Hash.new(0)
        @edge_sites = {}
        @replays = {}.compare_by_identity
        # `part name => [[member, key, inner], ...]`: the rows filed while a `file_derived` part's builder ran.
        @builder_rows = {}
        # One `DependencyRecorder::Record` per `record_for` the consumer ran under.
        @records = []
      end

      # The record of the consumer's last `record_for`, or nil for a window that closed with none.
      def record = @records.last

      # The positive edges and the name-keyed edges of every record the consumer closed with.
      def sources = @records.each_with_object(Set.new) { |record, all| all.merge(record.sources) }

      def missing = @records.each_with_object(Set.new) { |record, all| all.merge(record.missing) }

      # Takes in what `other` filed: a span's rows on its way out, or an earlier window of the same consumer. A
      # row keeps the site it was first filed at.
      def absorb(other)
        other.rows.each do |member, by_key|
          mine = (@rows[member] ||= {})
          by_key.each { |key, by_inner| mine[key] = by_inner.merge(mine[key] || {}) }
        end
        other.scans.each { |scan, count| @scans[scan] += count }
        @edge_sites.replace(other.edge_sites.merge(@edge_sites))
        other.replays.each_key { |read_set| @replays[read_set] = true }
        other.builder_rows.each { |part, rows| (@builder_rows[part] ||= []).concat(rows) }
        @records.unshift(*other.records)
        self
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

      # A consumer analysed twice in one audit keeps one window: the later one takes in the earlier one's rows,
      # filings and records.
      def open(consumer)
        window = Window.new(consumer.to_s)
        @stack.push(window)
        yield window
      ensure
        @stack.pop
        earlier = @windows[window.consumer]
        window.absorb(earlier) unless earlier.nil?
        @windows[window.consumer] = window
      end

      # Runs the block with a window of its own and answers what it filed, as `[member, key, inner]` rows (the
      # whole-table reads among them, under {Scope::DiscoveryView::ALL}); the enclosing window takes all of it in
      # and holds the rows under `part`. A span sees every row its block files, including one the enclosing
      # window already held.
      def span(part)
        outer = current
        inner = Window.new(outer.consumer)
        @stack.push(inner)
        yield
      ensure
        @stack.pop
        filed = inner.each_row.map { |member, key, inner_key, _| [member, key, inner_key] }
        outer.absorb(inner)
        (outer.builder_rows[part] ||= []).concat(filed)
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

    # The files whose frames are never a reader's or a filer's site.
    PLUMBING = [__FILE__, File.expand_path("scope/discovery_view.rb", __dir__),
                File.expand_path("analysis/dependency_recorder.rb", __dir__),
                File.expand_path("memo_audit.rb", __dir__)].map(&:freeze).freeze

    @enabled = false
    @log = nil
    @fault = nil
    @views = nil
    @hooked_builders = nil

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
      return raw_handoff(member, table) if Scope::DiscoveryIndex::WorldRegistry::RAW_HANDOFFS.key?(member)

      views = (@views ||= ObjectSpace::WeakMap.new)
      family = views[table]
      views[table] = family = {} if family.nil?
      family[member] ||= Scope::DiscoveryView.new(member, table, self, family)
    end

    # A member no view covers yet: the table itself, with each read of it filed as a whole-table read at its site.
    # The site is the reader's: the frames named after the member are the delegators it came through
    # (`Scope#discovered_global_write_census`), which every reader shares.
    def raw_handoff(member, table)
      log = @log
      named = log.nil? || !log.sites ? nil : site(member.name)
      file_scan(member, Scope::DiscoveryView::ALL, :raw_handoff, named)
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
    # `delegator` names a method whose frames are passed over too.
    def site(delegator = nil)
      location = caller_locations(2, 12).find do |frame|
        !PLUMBING.include?(frame.path) && (delegator.nil? || frame.base_label != delegator)
      end
      location ? "#{location.path}:#{location.lineno}" : nil
    end

    def window(consumer, &)
      log = @log
      return yield(nil) if log.nil?

      install_builder_hooks
      log.open(consumer, &)
    end

    def memo(label, &)
      log = @log
      log.nil? ? yield : log.memo(label, &)
    end

    def span(part, &)
      log = @log
      log.nil? ? yield : log.span(part, &)
    end

    def note_edge(path_line)
      log = @log
      return if log.nil? || !log.sites || path_line.nil?

      path = path_line.split(":", 2).first
      log.current.edge_sites[path] ||= site unless path.nil? || path.empty?
    end

    def note_replay(read_set)
      log = @log
      log.current.replays[read_set] = true unless log.nil?
    end

    # The log of the audit in progress, or nil.
    def log = @log

    # Prepends the hooks. Idempotent, and never undone: each hook asks {enabled?} first.
    def install!
      return if Scope::DiscoveryIndex.include?(IndexHook)

      Scope::DiscoveryIndex.prepend(IndexHook)
      Analysis::DependencyRecorder.singleton_class.prepend(RecorderHook)
      MemoAudit.singleton_class.prepend(MemoHook)
    end

    # Wraps the builder of each `file_derived` part in a span named after the part, once. It runs when the first
    # window opens and not from {install!}: the switch in the environment turns the audit on while this file loads,
    # which is before the builders' own files do. A part whose `by:` names no module raises here, so the registry
    # cannot name a builder that does not exist.
    def install_builder_hooks
      return unless @hooked_builders.nil?

      builders = Scope::DiscoveryIndex::WorldRegistry.builders
      @hooked_builders = builders.keys
      builders.each do |part, (owner, name)|
        hook = Module.new do
          define_method(name) do |*args, **options, &block|
            next super(*args, **options, &block) unless ReadAudit.enabled?

            ReadAudit.span(part) { super(*args, **options, &block) }
          end
        end
        Object.const_get(owner).singleton_class.prepend(hook)
      end
    end

    # The {Scope::DiscoveryIndex} readers of the members a view covers, and `with`, which takes the views off again.
    module IndexHook
      Scope::DiscoveryIndex::WorldRegistry.viewed_members.each do |member|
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
          window.records << record unless window.nil?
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
