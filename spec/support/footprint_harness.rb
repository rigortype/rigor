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
#   the same key moved, or where the file's header anchors moved ({#correspondence_violations});
# - a `file_derived` member is built by a builder that reads the project world, so an entry of it moved only if a
#   keyed row the consumer filed meets a moved seed row ({#builder_violations}).
#
# Def nodes are compared by their file, offset and source: a walked file's nodes are new objects on every run.
module FootprintHarness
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
    Observation.new(seed: seed, index: index, rows: keyed_rows(log.windows.fetch(File.join(root, consumer))))
  end

  # `[member, key, inner]` for every index entry of a fold member that moved where the seed's did not. Empty when
  # the header anchors moved: a re-anchored header re-keys a class in every table at once.
  def correspondence_violations(before, after)
    return [] if before.seed[:header_anchors] != after.seed[:header_anchors]

    members = Rigor::Scope::DiscoveryIndex::WorldRegistry.fold_members
    moved_rows(before.index, after.index, members) - moved_rows(before.seed, after.seed, members)
  end

  # `[member, key, inner]` for every moved entry of a file-derived member, when no keyed row the consumer filed
  # meets a moved seed row; empty otherwise.
  def builder_violations(before, after)
    parts = Rigor::Scope::DiscoveryIndex::WorldRegistry::PARTS
    derived = parts.select { |part| part.validator == :file_derived }.flat_map(&:fills)
    moved = moved_rows(before.index, after.index, derived)
    return [] if moved.empty?

    seed_moved = moved_rows(before.seed, after.seed, Rigor::Scope::DiscoveryIndex::WorldRegistry.viewed_members)
    before.rows.any? { |row| seed_moved.any? { |other| meets?(row, other) } } ? [] : moved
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

  def keyed_rows(window)
    window.each_row.filter_map do |member, key, inner, _|
      [member, key, inner] unless [Rigor::Scope::DiscoveryView::ALL, Rigor::Scope::DiscoveryView::EMPTY].include?(key)
    end
  end

  # Whether a filed row names the entry a moved row names: the same member and key, and the same inner key unless
  # either row stands for the whole entry.
  def meets?(row, moved)
    return false unless row[0] == moved[0] && row[1] == moved[1]

    whole = [nil, Rigor::Scope::DiscoveryView::ALL, Rigor::Scope::DiscoveryView::PRESENT]
    whole.include?(row[2]) || whole.include?(moved[2]) || row[2] == moved[2]
  end
end
