# frozen_string_literal: true

require "rigor/read_audit/report"

# ADR-134 invariant I4 (slice S2) — the footprint harness: what one file's per-file discovery index is a function
# of. It analyses a project twice, before and after an edit to a file other than `consumer`, and compares, for
# `consumer`:
#
# - the **seed**: the project world its analysis starts from (`Scope#discovery` before `ScopeIndexer.index`);
# - the **index**: the per-file discovery index `ScopeIndexer.index` builds on top of it;
# - the **rows** its first analysis filed (`Rigor::ReadAudit`).
#
# The invariant has two halves, one per kind of member:
#
# - a member with a `fold` part obeys **key correspondence**: an index entry moved only where the seed's entry at
#   the same key moved, or under a name one of the file's own re-anchored headers took or gave up
#   ({#correspondence_violations});
# - a `file_derived` member is built by a builder that reads the project world, so an entry of it moved only if a
#   row its builder filed, while it ran, meets a moved seed row ({#builder_violations}).
#
# Def nodes are compared by their file, offset and source: a walked file's nodes are new objects on every run.
module FootprintHarness
  # `rows` is `{part name => [[member, key, inner], ...]}`: what each `file_derived` part's builder filed while it
  # built the consumer's index (`Rigor::ReadAudit::Window#builder_rows`).
  Observation = Data.define(:seed, :index, :rows)

  # Analyses `root`'s `lib` and observes `consumer` (a path relative to `root`).
  def observe(root, consumer)
    seed = index = nil
    watch = lambda do |path, parsed, scope, scope_index|
      next unless path == File.join(root, consumer)

      seed = tables(scope.discovery)
      index = tables(scope_index[parsed.value].discovery)
    end
    config = Rigor::Configuration.new("paths" => [File.join(root, "lib")])
    log = Rigor::ReadAudit.audit(sites: false) do
      guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil, record_dependencies: true,
                                              on_file_indexed: watch))
    end
    Observation.new(seed: seed, index: index, rows: log.windows.fetch(File.join(root, consumer)).builder_rows)
  end

  # `[member, key, inner]` for every index entry of a fold member that moved where the seed's did not, and whose
  # key is no name a moved header anchor of the consumer's own names: a re-anchored header re-keys its class in
  # every table at once, under the name it took and the name it gave up, and under no other.
  def correspondence_violations(before, after)
    members = Rigor::Scope::DiscoveryIndex::WorldRegistry.fold_members
    unmatched = moved_rows(before.index, after.index, members) - moved_rows(before.seed, after.seed, members)
    names = reanchored_names(before, after)
    unmatched.reject { |_, key, _| names.include?(key) }
  end

  # The names the consumer's own headers moved between: for each anchor row that moved in the seed and that the
  # consumer's index holds a class under, the name as written and the name settled before and after.
  def reanchored_names(before, after)
    moved = moved_rows(before.seed, after.seed, [:header_anchors]).map { |_, written, _| written }
    names = moved.flat_map do |written|
      [written, before.seed.dig(:header_anchors, written), after.seed.dig(:header_anchors, written)]
    end
    own = [before, after].flat_map { |seen| seen.index.fetch(:discovered_classes, {}).keys }
    names.flatten.compact.grep(String).select { |name| own.include?(name) }.to_set
  end

  # `[member, key, inner]` for every moved entry of a file-derived member that its builder's rows do not account
  # for. A part's moved entries are accounted for when a row its builder filed meets a moved seed row; a part whose
  # builder filed no such row has every one of its moved entries reported. The rows are the builder's alone: what
  # the rest of the consumer's analysis read says nothing about what its index was built from.
  def builder_violations(before, after)
    seed_moved = moved_rows(before.seed, after.seed, Rigor::Scope::DiscoveryIndex::WorldRegistry.viewed_members)
    parts = Rigor::Scope::DiscoveryIndex::WorldRegistry::PARTS.select { |part| part.validator == :file_derived }
    parts.flat_map do |part|
      moved = moved_rows(before.index, after.index, part.fills)
      rows = before.rows.fetch(part.name, [])
      met = seed_moved.any? { |entry| rows.any? { |row| meets?(row, entry, before, after) } }
      met ? [] : moved
    end
  end

  def moved_rows(left, right, members)
    Rigor::ReadAudit::FoldWorld.moved(left.slice(*members), right.slice(*members))
  end

  private

  def tables(discovery)
    discovery.to_h.slice(*Rigor::Scope::DiscoveryIndex::WorldRegistry.viewed_members).transform_values { |table| canonical(table) }
  end

  def canonical(value)
    case value
    when Hash then value.to_h { |key, entry| [canonical(key), canonical(entry)] }
    when Array then value.map { |entry| canonical(entry) }
    when Set then value.to_set { |entry| canonical(entry) }
    when Prism::Node then [:node, value.location.start_offset, value.slice]
    when Rigor::Inference::DefHandle then [:handle, value.name, value.fingerprint, value.nesting]
    else value
    end
  end

  # Whether a filed row names the entry a moved row names: the same member and key, and then the same inner key, a
  # row or a move of the whole entry, a bucket's enumeration, or a read of the bucket's
  # presence where the bucket came or went. A presence row says nothing of the entries under it, and a whole-table
  # read (`(member, ALL)`, `(member, EMPTY)`) meets nothing: it would account for any move of its member, so a
  # builder is held to its keyed rows.
  def meets?(row, moved, before, after)
    return false unless row[0] == moved[0] && row[1] == moved[1]
    return true if row[2].nil? || moved[2].nil? || row[2] == Rigor::Scope::DiscoveryView::ALL
    return row[2] == moved[2] unless row[2] == Rigor::Scope::DiscoveryView::PRESENT

    before.seed.fetch(row[0], {}).key?(row[1]) != after.seed.fetch(row[0], {}).key?(row[1])
  end
end
