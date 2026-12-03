# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/read_audit/report"

# ADR-134 invariant I5b (slice S2, measurement O15) — the purity harness: a `fold` part of the world is a function
# of the per-file seed bundles alone. One bundle set is folded twice, the second time under a changed signature
# file, a changed symlink, a changed environment variable and another working directory, and the two worlds must not
# differ at any row. A part that read any of those would have to be stored, not re-derived (WD3; #3535 was a
# re-derived part that was not pure).
RSpec.describe Rigor::ReadAudit::FoldWorld do
  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-fold-world-")) }
  let(:registry) { Rigor::Scope::DiscoveryIndex::WorldRegistry }
  # A project that fills the fold's tables: defs on both sides, the three mixin lists, an extend whose fold derives
  # singleton entries, a compact header the fold re-anchors, layouts, a refinement, constants (a memo among them),
  # a visibility, a conditional def, a global write and a mixin whose position is not a fact.
  let(:base_source) do
    <<~RUBY
      module Helper
        def build = 1
      end

      module Loud
        refine String do
          def shout = upcase
        end
      end

      class Base
        include Helper
        extend Helper
        prepend Comparable
        LIMIT = 10
        CACHE ||= {}

        def self.make = new

        def call = helper

        private

        def helper = LIMIT
      end
    RUBY
  end
  let(:shape_source) do
    <<~RUBY
      Point = Data.define(:x, :y)
      Pair = Struct.new(:left, :right)

      class Shape < Base
        include Enumerable
        include Helper

        if ENV["FAST"]
          def call = 2
        end

        def each
          $stdout = nil
          yield 1
        end

        def self.boot = extend(Comparable)
      end
    RUBY
  end
  let(:wrap_source) do
    <<~RUBY
      class Outer
      end

      module Wrap
        class Outer::Leaf
          def leaf = 1
        end
      end
    RUBY
  end

  around { |example| Dir.chdir(tmp) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  def write(relative, body)
    FileUtils.mkdir_p(File.dirname(relative))
    File.write(relative, body)
    relative
  end

  def project
    [write("lib/base.rb", base_source), write("lib/shape.rb", shape_source), write("lib/wrap.rb", wrap_source)]
  end

  def fold(paths) = described_class.from_bundles(described_class.bundles(paths), paths)

  describe ".from_bundles" do
    it "folds only members the registry lists as fold parts" do
      world = fold(project)

      expect(world.keys - registry.fold_members).to eq([])
      expect(world.keys).to include(:discovered_def_nodes, :discovered_singleton_def_nodes, :discovered_includes,
                                    :discovered_prepends, :discovered_extends, :header_anchors, :data_member_layouts,
                                    :struct_member_layouts, :discovered_refinements, :in_source_constants,
                                    :constant_writers, :constant_sources, :discovered_method_visibilities,
                                    :discovered_global_write_census, :contested_discovered_def_nodes)
    end

    # The converse: a member the registry files under a fold part that the fold cannot produce is a row the census
    # reads as absent whatever the project holds (`constant_sources` was one).
    it "produces every member the registry lists under a fold part" do
      expect(registry.fold_members - fold(project).keys).to eq([])
    end

    # `ScopeIndexer.fold_seed_bundles` is the incremental discovery's fold with its file reads taken out.
    it "equals the discovery pass that served every file from its bundle" do
      paths = project
      bundles = described_class.bundles(paths)
      served = Rigor::Inference::ScopeIndexer.discovered_project_index_incremental(paths, seed_bundles: bundles)

      expect(served.fetch(:bundles).values).to all(satisfy { |bundle| bundles.value?(bundle) })
      seeded = Rigor::Inference::ProjectSeedTables.from_index(served)
                                                  .merge(constant_sources: served.dig(:def_index, :constant_sources))
      expect(seeded.fetch(:constant_sources)).not_to be_empty

      expect(described_class.moved(described_class.from_bundles(bundles, paths), seeded)).to eq([])
    end

    it "reads no file: the bundles alone decide the world" do
      paths = project
      bundles = described_class.bundles(paths)
      world = described_class.from_bundles(bundles, paths)
      paths.each { |path| File.write(path, "class Rewritten\nend\n") }

      expect(described_class.moved(world, described_class.from_bundles(bundles, paths))).to eq([])
    end
  end

  describe "purity (I5b)" do
    # The four things a fold must not read. Each is changed before the block runs, which is the second fold.
    def perturbed(&)
      write("sig/base.rbs", "class Base\n  def call: () -> String\nend\n")
      FileUtils.mkdir_p("elsewhere")
      File.symlink(File.join(tmp, "elsewhere"), "lib/linked")
      ENV["RIGOR_FOLD_PURITY_PROBE"] = "1"
      ENV["FAST"] = "1"
      Dir.chdir("elsewhere", &)
    end

    after do
      ENV.delete("RIGOR_FOLD_PURITY_PROBE")
      ENV.delete("FAST")
    end

    it "re-derives an equal world under a changed sig file, symlink, environment variable and directory" do
      paths = project
      bundles = described_class.bundles(paths)
      world = described_class.from_bundles(bundles, paths)
      again = perturbed { described_class.from_bundles(bundles, paths) }

      expect(again.keys).to eq(world.keys)
      expect(described_class.moved(world, again)).to eq([])
    end

    # The harness can fail: a projection that reads the environment yields a world that differs at its rows.
    it "reports a part that reads an environment variable" do
      tables = Rigor::Inference::ProjectSeedTables
      allow(tables).to receive(:published_constant_names).and_wrap_original do |pure, values|
        ENV["RIGOR_FOLD_PURITY_PROBE"] ? Set["PROBE"] : pure.call(values)
      end
      paths = project
      bundles = described_class.bundles(paths)
      world = described_class.from_bundles(bundles, paths)
      again = perturbed { described_class.from_bundles(bundles, paths) }

      expect(described_class.moved(world, again).map(&:first).uniq).to eq([:published_constant_names])
    end

    it "walks an equal bundle for a file whose bytes did not change, under the same perturbation" do
      paths = project.map { |path| File.join(tmp, path) }
      world = fold(paths)

      expect(described_class.moved(world, perturbed { fold(paths) })).to eq([])
    end
  end

  describe ".moved" do
    let(:paths) { project }

    def edit(path, from, to)
      before = fold(paths)
      File.write(path, File.read(path).sub(from, to))
      described_class.moved(before, fold(paths))
    end

    it "is empty for two folds of one tree" do
      expect(described_class.moved(fold(paths), fold(paths))).to eq([])
    end

    it "names the row of an edited def, and no other" do
      expect(edit("lib/base.rb", "def build = 1", "def build = 2").map { |row| row.first(2) }.uniq)
        .to contain_exactly([:discovered_def_nodes, "Helper"], [:discovered_singleton_def_nodes, "Base"])
    end

    # Exact comparison, order included: the mixin lists are ordered, and the order decides which def wins.
    it "moves a mixin list whose order alone changed" do
      rows = edit("lib/shape.rb", "include Enumerable\n  include Helper", "include Helper\n  include Enumerable")

      expect(rows).to include([:discovered_includes, "Shape", nil])
    end

    # The finalize pass: an extender's singleton entries come from the extended module's defs, so a file moves a
    # row keyed by a class it never names.
    it "moves an extender's singleton entry when the extended module gains a def" do
      rows = edit("lib/base.rb", "def build = 1", "def build = 1\n\n  def extra = 2")

      expect(rows).to include([:discovered_singleton_def_nodes, "Base", :extra])
    end

    it "moves a nested table's presence apart from its entries" do
      rows = edit("lib/wrap.rb", "class Outer\nend\n", "class Outer\n  def top = 1\nend\n")

      expect(rows).to include([:discovered_def_nodes, "Outer", described_class::PRESENT],
                              [:discovered_def_nodes, "Outer", :top])
    end
  end
end
