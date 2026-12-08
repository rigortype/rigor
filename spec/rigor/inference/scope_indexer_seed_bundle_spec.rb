# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "digest"
require "rigor/inference/scope_indexer"
require "rigor/inference/def_node_resolver"

# ADR-85 WD2 — the seed-bundle fold. The core correctness property: rebuilding the cross-file discovery index
# from cached per-file bundles (re-walking only changed files) is byte-identical to a fresh parse+walk of the
# whole tree, for every plain-data table AND for the def-node tables once resolved to (node_id, name,
# fingerprint) triples. The `--verify-incremental` gate is the end-to-end backstop; this pins the algorithm in
# isolation.
RSpec.describe Rigor::Inference::ScopeIndexer do
  # A three-file project exercising cross-file reopening, inheritance, includes, singleton defs, a Data.define,
  # a `Class.new` constant, and — issue #707 — a COMPACT declaration, whose `Module.nesting` is the one entry
  # `["Shop::Compact"]` where the nested spelling of the same class would record two. Without it the chain
  # comparison could not tell a carried chain from a re-derived one: both spellings render the same class name.
  def write_project(dir)
    write_project_a(dir)
    File.write(File.join(dir, "b.rb"), <<~RUBY)
      module Shop
        class Widget < Base
          def price = 10
          def name = "w"
        end
        Point = Data.define(:x, :y)
        Boom = Class.new(StandardError)
      end
    RUBY
    File.write(File.join(dir, "c.rb"), <<~RUBY)
      module Shop
        class Widget
          def discount = 2
        end
      end
    RUBY
    %w[a.rb b.rb c.rb].map { |f| File.join(dir, f) }
  end

  def write_project_a(dir)
    File.write(File.join(dir, "a.rb"), <<~RUBY)
      module Shop
        class Base
          def tag = "base"
          def self.make = new
        end
        include Comparable
      end

      class Shop::Compact
        include Enumerable
        def build = 1
        def self.build_all = new
      end
    RUBY
  end

  # Resolve a def-node table (live nodes OR DefHandles) to comparable (node_id, name, fingerprint, nesting)
  # rows. Issue #707 — the chain is part of the equivalence, not an extra: `def_nestings` is keyed by node
  # IDENTITY, so a bundle can only carry it ON the row, and a fold that dropped it would still compare equal
  # on every other table while a warm run resolved a different constant than a cold one. For a live node the
  # chain comes from the index's own `def_nestings` table; for a handle, off the handle.
  # Issue #3537 — a live node's fingerprint is taken under its file's parse context, as the bundle row's was. The
  # node does not name its file, so the path comes from the def's `sources` row, as `Runner#symbol_fingerprints`
  # reads it.
  def normalize_defs(index, key)
    sources = index[key == :def_nodes ? :def_sources : :singleton_def_sources]
    index[key].to_h do |class_name, methods|
      [class_name, methods.to_h { |name, value| [name, normalize_def(index, value, sources.dig(class_name, name))] }]
    end
  end

  def normalize_def(index, value, source)
    return [value.node_id, value.name, value.fingerprint, value.nesting] if value.is_a?(Rigor::Inference::DefHandle)

    context = index[:parse_contexts][source.to_s.split(":", 2).first]
    fingerprint = Rigor::Inference::ScopeIndexer::ParseContext.def_fingerprint(value, context)
    [value.node_id, value.name.to_s, fingerprint, index[:def_nestings][value]]
  end

  # Issue #724 — derive the plain tables from the accumulator rather than restating them by hand,
  # so a new table is compared by default and only def-node / def-nesting tables need custom normalization.
  def non_plain_tables
    %i[def_nodes singleton_def_nodes def_nestings].freeze
  end

  def plain_tables
    @plain_tables ||= (described_class.new_def_index_accumulator.keys - non_plain_tables).freeze
  end

  def expect_index_equivalent(actual, reference)
    expect(actual[:classes]).to eq(reference[:classes])
    a = actual[:def_index]
    r = reference[:def_index]
    expect(plain_tables + non_plain_tables)
      .to match_array(described_class.new_def_index_accumulator.keys)
    plain_tables.each { |key| expect(a[key]).to eq(r[key]), "#{key} diverged" }
    expect_def_tables_equivalent(a, r, :def_nodes)
    expect_def_tables_equivalent(a, r, :singleton_def_nodes)
  end

  def expect_def_tables_equivalent(actual, reference, key)
    expect(normalize_defs(actual, key)).to eq(normalize_defs(reference, key)), "#{key} diverged"
  end

  # Issue #682 — the value the parity above is carrying, spelled out: the compact `class Shop::Compact` in
  # a.rb records the EMPTY header nesting (its ancestor names resolve at the top level), while the nested
  # `module Shop; class Widget` in b.rb records `["Shop"]`. Both spellings render the class name they share,
  # so nothing else in the index distinguishes them. Each site names an ancestor — `Compact` an `include`,
  # `Widget` a superclass — because #708's review made that the condition for recording a chain at all: a
  # site that names no ancestor has none for its cref to govern. Issue #728 keys the recorded chain by that
  # ancestor NAME, so the assertion asks for the name each site wrote.
  it "records the header nesting each spelling is written in" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      table = described_class.discovered_project_index_for_paths(paths)[:def_index][:header_nestings]

      expect(table["Shop::Compact"]["Enumerable"]).to eq([])
      expect(table["Shop::Widget"]["Base"]).to eq(["Shop"])
    end
  end

  it "cold fold (empty bundles) is byte-identical to a fresh walk and keeps live nodes" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      reference = described_class.discovered_project_index_for_paths(paths)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})

      expect_index_equivalent(cold, reference)
      # Cold = every file re-walked → live nodes throughout.
      cold[:def_index][:def_nodes].each_value do |methods|
        methods.each_value { |v| expect(v).to be_a(Prism::DefNode) }
      end
      expect(cold[:bundles].keys).to match_array(paths)
    end
  end

  it "warm fold (all cached) is byte-identical to a fresh walk and stores handles" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      reference = described_class.discovered_project_index_for_paths(paths)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})
      warm = described_class.discovered_project_index_incremental(paths, seed_bundles: cold[:bundles])

      expect_index_equivalent(warm, reference)
      # Nothing changed → every def-node is a lazy handle (no file re-parsed for its body).
      warm[:def_index][:def_nodes].each_value do |methods|
        methods.each_value { |v| expect(v).to be_a(Rigor::Inference::DefHandle) }
      end
    end
  end

  it "matches a fresh walk of the edited tree after a single-file change (mixed live + handles)" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})

      # Edit b.rb: change a body and add a method.
      File.write(paths[1], <<~RUBY)
        module Shop
          class Widget < Base
            def price = 42
            def name = "w"
            def sku = "s1"
          end
          Point = Data.define(:x, :y)
          Boom = Class.new(StandardError)
        end
      RUBY

      reference = described_class.discovered_project_index_for_paths(paths)
      warm = described_class.discovered_project_index_incremental(paths, seed_bundles: cold[:bundles])

      expect_index_equivalent(warm, reference)
      # b.rb was re-walked (digest changed) → its methods are live; a.rb / c.rb served from bundles → handles.
      expect(warm[:def_index][:def_nodes]["Shop::Widget"][:price]).to be_a(Prism::DefNode)
      expect(warm[:def_index][:def_nodes]["Shop::Base"][:tag]).to be_a(Rigor::Inference::DefHandle)
      expect(warm[:def_index][:def_nodes]["Shop::Widget"][:sku]).to be_a(Prism::DefNode)
    end
  end

  it "drops a removed file and adds a new one against the same bundle set" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})

      File.delete(paths[2]) # remove c.rb
      d = File.join(dir, "d.rb")
      File.write(d, "module Shop\n  class Gadget\n    def go = 1\n  end\nend\n")
      new_paths = [paths[0], paths[1], d]

      reference = described_class.discovered_project_index_for_paths(new_paths)
      warm = described_class.discovered_project_index_incremental(new_paths, seed_bundles: cold[:bundles])

      expect_index_equivalent(warm, reference)
      expect(warm[:bundles].keys).to match_array(new_paths) # c.rb's bundle dropped, d.rb's added
    end
  end

  # Issue #707 — the chain the bundle carries must be the chain the DECLARATION records, and for a compact
  # declaration that is the single qualified entry. Pinned as a value rather than only through the
  # equivalence, so a fold that carried the same WRONG chain on both sides would still be caught.
  it "carries a compact declaration's one-entry Module.nesting onto the handle" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})
      warm = described_class.discovered_project_index_incremental(paths, seed_bundles: cold[:bundles])

      compact = warm[:def_index][:def_nodes]["Shop::Compact"][:build]
      nested = warm[:def_index][:def_nodes]["Shop::Base"][:tag]
      singleton = warm[:def_index][:singleton_def_nodes]["Shop::Compact"][:build_all]

      expect(compact.nesting).to eq(["Shop::Compact"])
      expect(nested.nesting).to eq(["Shop::Base", "Shop"])
      expect(singleton.nesting).to eq(["Shop::Compact"])
    end
  end

  # Issue #707 — the reason a rehydration memo is NOT a second source for the same fact: OBJECT PROVENANCE.
  # `DefNodeResolver` runs its own `Prism.parse`, and both tables are `compare_by_identity`, so a node it
  # mints is never the object one of the analyzer's own walks produced and no node can be a key in both. That
  # is the load-bearing claim behind the reader's `table || rehydration` order, so it is COMPUTED here rather
  # than argued: were a resolved node ever also an index key, the fallback could silently prefer a stale chain
  # over a live one.
  #
  # The claim is deliberately about the PARSE and not about files. A file-level version — "a file is either
  # re-walked or bundle-served, never both in one run" — is FALSE and was asserted before it was measured: an
  # unchanged file re-analysed as a dependent is bundle-served by this fold AND walked live by
  # `merge_def_node_tables` for its own per-file index. The example below therefore takes a MIXED run and
  # checks identities, which is what actually holds.
  it "keeps the index table and the resolver rehydration disjoint over the same run" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})
      # Edit b.rb so the run is MIXED: b.rb re-walked (live nodes), a.rb / c.rb served from bundles (handles).
      File.write(paths[1], "module Shop\n  class Widget < Base\n    def price = 42\n  end\nend\n")
      warm = described_class.discovered_project_index_incremental(paths, seed_bundles: cold[:bundles])
      nestings = warm[:def_index][:def_nestings]

      Rigor::Inference::DefNodeResolver.with_run do
        bundled = Rigor::Inference::DefNodeResolver.resolve(
          warm[:def_index][:def_nodes]["Shop::Compact"][:build]
        )
        live = warm[:def_index][:def_nodes]["Shop::Widget"][:price]

        # The bundle-served def: minted by the resolver's own parse, so the index cannot key it — the
        # rehydration is the ONLY answer, and it is the chain the declaration recorded.
        expect(nestings).not_to have_key(bundled)
        expect(Rigor::Inference::DefNodeResolver.rehydrated_nesting(bundled)).to eq(["Shop::Compact"])

        # The re-walked def, in the same run: the index owns it and the rehydration knows nothing about it.
        expect(live).to be_a(Prism::DefNode)
        expect(nestings[live]).to eq(["Shop::Widget", "Shop"])
        expect(Rigor::Inference::DefNodeResolver.rehydrated_nesting(live)).to be_nil
      end
    end
  end

  it "produces Marshal-clean bundles (they ride the snapshot blob)" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})
      expect { Marshal.dump(cold[:bundles]) }.not_to raise_error
      round_tripped = Marshal.load(Marshal.dump(cold[:bundles]))
      warm = described_class.discovered_project_index_incremental(paths, seed_bundles: round_tripped)
      expect_index_equivalent(warm, described_class.discovered_project_index_for_paths(paths))
    end
  end

  # ADR-137 S1 (#3774) — Marshal thaws what it loads, and the seed carries the surface-write rows to pool workers, so a
  # warm fold re-freezes them as deeply as a cold walk files them.
  it "keeps a round-tripped bundle's surface-write rows shareable" do
    Dir.mktmpdir do |dir|
      paths = write_project(dir)
      cold = described_class.discovered_project_index_incremental(paths, seed_bundles: {})
      round_tripped = Marshal.load(Marshal.dump(cold[:bundles]))
      warm = described_class.discovered_project_index_incremental(paths, seed_bundles: round_tripped)
      rows = warm[:def_index][:surface_writes]

      expect(rows).not_to be_empty
      expect(rows.values).to all(satisfy { |file_rows| Ractor.shareable?(file_rows) })
    end
  end

  # ADR-137 S1 (#3774) — a cache written before the rows existed has no `surface_writes` member, so both formats moved:
  # an older descriptor or snapshot is discarded rather than read back with the member missing.
  it "bumps both cache formats past the ones that had no surface-write rows" do
    expect(Rigor::Cache::Descriptor::SCHEMA_VERSION).to be >= 23
    expect(Rigor::Cache::IncrementalSnapshot::SCHEMA).to be >= 58
  end

  # Issue #724 Gate — removing any one of all plain tables from the fold must fail equivalence,
  # ensuring that no table is checked vacuously.
  describe "equivalence gate discrimination (#724)" do
    # Issue #722 — the compact header inside `module Wrap` is what makes `compact_headers` non-empty, so
    # stripping that table is discriminating like every other. No top-level `Nest` is declared, so the
    # header is a CANDIDATE the whole-project adjudication declines: the recorded keys stay put and the
    # rest of this fixture's expectations are untouched.
    #
    # Issue #1123 — the `prepend` is what keeps the `prepends` table non-empty, for the same reason: an
    # empty table on both sides of the comparison would let stripping it pass vacuously. The guarded `include`
    # does the same for `unpositioned_mixins`.
    def discrimination_fixture_source
      <<~RUBY
        class Parent
          def inherited_m = 1
        end
        class Child < Parent
          include Enumerable
          include Kernel if defined?(Kernel)
          prepend Comparable
          extend Comparable
          CONST = 42
          def foo = 1
          def self.bar = 2
          protected :foo
        end
        DataStruct = Data.define(:a, :b)
        NormalStruct = Struct.new(:x, :y)
        class << NormalStruct
          def made = 1
        end
        module Wrap
          class Nest::Leaf
            def leaf_m = 3
          end
        end
      RUBY
    end

    it "fails equivalence when any plain table is stripped from the compared index" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "ext.rb"), discrimination_fixture_source)
        paths = [File.join(dir, "ext.rb")]
        reference = described_class.discovered_project_index_for_paths(paths)

        plain_tables.each do |table_key|
          tampered = {
            classes: reference[:classes],
            def_index: reference[:def_index].merge(table_key => {})
          }
          expect { expect_index_equivalent(tampered, reference) }
            .to raise_error(RSpec::Expectations::ExpectationNotMetError, /#{table_key} diverged/)
        end
      end
    end
  end
end
