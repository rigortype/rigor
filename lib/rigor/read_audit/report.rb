# frozen_string_literal: true

require_relative "contributors"

module Rigor
  module ReadAudit
    # The census of one audited run (ADR-134 slice S2, measurements O3 and O5): each row a consumer filed, set
    # against the ADR-46 edges the same window filed.
    #
    # A row is **covered by path** when the consumer holds a positive edge to every other file that contributes to
    # the row's entry ({Contributors}). Failing that it is covered **by name** when the consumer holds a name-keyed
    # edge (`"kind:name"`) whose name is the row's key, its last segment, its inner key, or `key#inner` /
    # `key.inner`. The match ignores the edge's kind, so "by name" is the lenient reading: it says an edge mentions
    # the entry, not that every change of the entry fires it. A row with neither is {#uncovered}.
    #
    # A whole-table read (`(member, ALL)`, `(member, EMPTY)`) is not judged row by row: every file contributes to
    # it, so it is covered only by an edge to every file. {#scan_sites} lists those reads by site instead, with how
    # far each fans out. The per-file build's merges are among them (a `seed.merge(file)` in
    # `Inference::ScopeIndexer`); ADR-134 WD4 holds those to key correspondence, which the footprint harness checks.
    #
    # In the other direction, a positive edge to a file none of the window's keyed rows has among its contributors is an
    # {#unexplained_edges unexplained edge}: a read the recorder caught and no view saw. A view that loses a filing
    # shows up there (the fault-injection spec), and so does an edge a memo hit replayed, which is marked. A row
    # every folded file contributes to explains no edge, as a whole-table read explains none: it names every file,
    # so it would explain any edge at all (`discovered_parameter_envelopes` holds such a row under a marker key).
    # {#universal_rows} counts them.
    #
    # {#outside_rows} are the rows filed outside every window: a read no consumer's record can cover, made by a
    # pre-pass or by the run's own setup.
    class Report
      Row = Data.define(:consumer, :member, :key, :inner, :kind, :coverage, :others, :site)
      Edge = Data.define(:consumer, :path, :site, :replayed)

      SCAN_KINDS = %i[table_all empty].freeze
      # The key the top-level defs are filed under, which a `toplevel:<name>` edge names without spelling it.
      TOPLEVEL = "<toplevel>"
      BUILD_SITE = %r{/lib/rigor/(inference/scope_indexer|source/parameter_envelope)}
      ALL = Scope::DiscoveryView::ALL
      EMPTY = Scope::DiscoveryView::EMPTY
      PRESENT = Scope::DiscoveryView::PRESENT
      private_constant :ALL, :EMPTY, :PRESENT

      # @param log — the {Log} of the run.
      # @param contributors — the {Contributors} of the files the run analysed.
      def initialize(log, contributors)
        @log = log
        @contributors = contributors
      end

      # Every row of every window that closed with a record.
      def rows
        @rows ||= windows.flat_map { |window| window_rows(window) }
      end

      # The keyed rows of a present entry another file contributes to, that no edge of the consumer covers.
      def uncovered = rows.select { |row| row.coverage == :none && !SCAN_KINDS.include?(row.kind) }

      # The rows of an absent entry that no name-keyed edge names: a file that adds the entry re-checks nothing.
      def absent_unnamed
        rows.select { |row| row.coverage == :absent_unnamed && !SCAN_KINDS.include?(row.kind) }
      end

      # `{member => {kind => {coverage => count}}}`
      def tally
        rows.each_with_object({}) do |row, table|
          by_coverage = ((table[row.member] ||= {})[row.kind] ||= Hash.new(0))
          by_coverage[row.coverage] += 1
        end
      end

      # The positive edges no row explains.
      def unexplained_edges
        @unexplained_edges ||= windows.flat_map { |window| window_unexplained(window) }
      end

      # `[member, key, inner]` of each keyed row some window filed that every folded file contributes to, with the
      # number of windows that filed it: the rows left out of what explains an edge.
      def universal_rows
        windows.each_with_object(Hash.new(0)) do |window, table|
          window.each_row do |member, key, inner, _|
            table[[member, key, inner]] += 1 if !SCAN_KINDS.include?(kind(key, inner)) && universal?(member, key, inner)
          end
        end
      end

      # `{member => rows}` for the rows filed outside every window, whole-table reads included.
      def outside_rows
        @log.outside.each_row.with_object(Hash.new(0)) { |(member, *), table| table[member] += 1 }
      end

      # `{[member, method, site] => [consumers, calls, fan-out, consumers no path edge covers]}` for the whole-table
      # reads made inside a consumer's window: the sanctioned `scan`, the unpinned messages and the raw hand-offs.
      # The fan-out is how many files contribute to the member.
      def scan_sites
        windows.each_with_object({}) do |window, table|
          window.scans.each do |(member, method, site), calls|
            entry = (table[[member, method, site]] ||= [0, 0, @contributors.of(member, ALL, nil).size, 0])
            entry[0] += 1
            entry[1] += calls
            others = @contributors.of(member, ALL, nil) - [window.consumer]
            entry[3] += 1 unless others.subset?(window.sources)
          end
        end
      end

      # Whether a scan site is the per-file build's (ADR-134 WD4), by its file.
      def self.build_site?(site) = site.is_a?(String) && BUILD_SITE.match?(site)

      # `{label => [misses, misses that read a row, rows read, {member => rows}]}`
      def memo_misses = @log.memo_misses

      def clean? = uncovered.empty? && unexplained_edges.reject(&:replayed).empty?

      private

      def windows = @log.windows.each_value.reject { |window| window.record.nil? }

      def window_rows(window)
        names = edge_names(window.missing)
        window.each_row.map do |member, key, inner, site|
          others = @contributors.of(member, key, inner) - [window.consumer]
          Row.new(consumer: window.consumer, member: member, key: key, inner: inner, kind: kind(key, inner),
                  coverage: coverage(window, names, member, key, inner, others), others: others.size, site: site)
        end
      end

      def kind(key, inner)
        return :table_all if key.equal?(ALL)
        return :empty if key.equal?(EMPTY)
        return :point if inner.nil?
        return :present if inner.equal?(PRESENT)

        inner.equal?(ALL) ? :bucket_all : :inner
      end

      def coverage(window, names, member, key, inner, others)
        registry = Scope::DiscoveryIndex::WorldRegistry
        return :unmodelled unless registry.fold_members.include?(member)

        if others.empty?
          return :own if @contributors.of(member, key, inner).include?(window.consumer)
          return :unmodelled unless registry.parts_for(member).all? { |part| part.validator == :fold }

          return named?(names, key, inner) ? :absent_named : :absent_unnamed
        end
        return :path if others.subset?(window.sources)

        named?(names, key, inner) ? :name : :none
      end

      # The names of the name-keyed edges, without their kinds, and the owner half of each `Owner#name` /
      # `Owner.name` (held as `[owner]`): a reader that found no bucket for `Owner` files its name edge for the entry
      # it went on to ask. A `toplevel:<name>` edge names the top-level def bucket without spelling it.
      def edge_names(missing)
        missing.each_with_object(Set.new) do |entry, names|
          kind, name = entry.split(":", 2)
          name = "#{TOPLEVEL}##{name}" if kind == "toplevel"
          names << name
          cut = name.index(/[#.]/)
          names << [name[0, cut]] if cut&.positive?
        end
      end

      def named?(names, key, inner)
        list = tokens(key, inner)
        list.any? { |token| names.include?(token) } ||
          ((inner.nil? || inner.equal?(PRESENT)) && list.any? { |token| names.include?([token]) })
      end

      def tokens(key, inner)
        keys = (key.is_a?(Array) ? key.flatten : [key]).map(&:to_s)
        keys += keys.map { |name| name.split("::").last }.compact
        return keys if inner.nil? || inner.equal?(PRESENT) || inner.equal?(ALL)

        inners = (inner.is_a?(Array) ? inner.flatten : [inner]).map(&:to_s)
        keys + inners + keys.product(inners).flat_map { |name, part| ["#{name}##{part}", "#{name}.#{part}"] } +
          inners.map { |part| "*##{part}" }
      end

      # Whether every folded file contributes to the row.
      def universal?(member, key, inner)
        files = @contributors.files
        files > 1 && @contributors.of(member, key, inner).size == files
      end

      def window_unexplained(window)
        explained = Set.new
        window.each_row do |member, key, inner, _|
          # A whole-table read names every file, so it would explain any edge: only a keyed row explains one, and
          # only one that does not name every file itself.
          next if SCAN_KINDS.include?(kind(key, inner)) || universal?(member, key, inner)

          explained.merge(@contributors.of(member, key, inner))
        end
        replayed = window.replays.each_key.flat_map { |read_set| read_set.reads.map(&:first) }.to_set
        (window.sources - explained).map do |path|
          Edge.new(consumer: window.consumer, path: path, site: window.edge_sites[path],
                   replayed: replayed.include?(path))
        end
      end
    end
  end
end
