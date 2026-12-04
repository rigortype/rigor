# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "tmpdir"
require "rigor/protection/discovery_seed"
require "rigor/reflection/definition_sites"
require_relative "../../support/definition_witness_fixtures"

# One fixture project on disk, with the fold over it and the scope seeded from that fold.
DefinitionSitesProject = Struct.new(:dir, :paths, :fold, :scope) do
  def path(name) = File.join(dir, name)
  def sites(source: nil) = Rigor::Reflection::DefinitionSites.for_fold(fold, source: source)
end

# ADR-119, amendment 2026-12-02 (A6–A8; #143 S2, issue #3562) — the site reader. Every expectation compares small
# values (statuses, byte slices, names): a bundle or a fold is never handed to a matcher, whose failure message
# would print it.
RSpec.describe Rigor::Reflection::DefinitionSites do
  let(:dirs) { [] }

  after { dirs.each { |dir| FileUtils.rm_rf(dir) } }

  def project(files)
    files = { "a.rb" => files } if files.is_a?(String)
    dir = Dir.mktmpdir("rigor-definition-sites-")
    dirs << dir
    paths = files.map { |name, source| File.join(dir, name).tap { |path| File.write(path, source) } }
    bundles = Rigor::Protection::DiscoverySeed.bundles(paths: paths)
    fold = Rigor::Protection::DiscoverySeed.fold_for_buffer(paths: paths, bundles: bundles, buffer: nil)
    base = Rigor::Scope.empty
    DefinitionSitesProject.new(dir, paths, fold, base.with_discovery(base.discovery.with(**fold.tables)))
  end

  def witness(id) = project(DefinitionWitnessFixtures::ALL.find { |fixture| fixture.id == id }.files)

  # `[mechanism, the definition's source, the selected name]` per site, read back from the file by the site's
  # own byte ranges. The mechanism is compared as a String: RSpec's failure report reads the failing expression's
  # tokens and never returns from one that holds the Symbol `:def`, which it takes for an unclosed `def`.
  def read_back(sites)
    sites.map do |site|
      bytes = File.binread(site.path)
      [site.mechanism.to_s, bytes.byteslice(site.range[0]...site.range[1]),
       bytes.byteslice(site.selection[0]...site.selection[1])]
    end
  end

  def answer(key_sites) = [key_sites.status, read_back(key_sites.sites)]

  # The fold with one handle row of `path` rewritten by the block, which gets and returns
  # `[node_id, name, fingerprint, nesting]`.
  def tampered(project, name, owner, method, table: :def_nodes)
    path = project.path(name)
    bundle = project.fold.bundles.fetch(path)
    row = yield(bundle.fetch(table).fetch(owner).fetch(method).dup)
    owners = bundle.fetch(table).merge(owner => bundle.fetch(table).fetch(owner).merge(method => row))
    bundles = project.fold.bundles.merge(path => bundle.merge(table => owners))
    described_class.new(bundles: bundles, renames: project.fold.renames,
                        discovery: project.fold.discovery)
  end

  describe "#method_sites" do
    it "reads a `def` as byte ranges into the bytes whose digest it carries" do
      source = "# é\nclass C\n  def greet = :c\nend\n"
      project = project(source)
      found = project.sites.method_sites("C", :greet, :instance)
      expect(answer(found)).to eq([:whole, [["def", "def greet = :c", "greet"]]])
      site = found.sites.first
      expect([site.path, site.digest,
              site.range]).to eq([project.path("a.rb"), Digest::SHA256.hexdigest(source), [15, 29]])
      expect(found.whole?).to be(true)
    end

    it "takes the side asked, and a String name" do
      project = project("class C\n  def greet = :i\n  def self.greet = :s\n  class << self; def other = 1; end\nend\n")
      sites = project.sites
      expect(answer(sites.method_sites("C", "greet",
                                       :singleton))).to eq([:whole, [["def", "def self.greet = :s", "greet"]]])
      expect(answer(sites.method_sites("C", :greet, :instance))).to eq([:whole, [["def", "def greet = :i", "greet"]]])
      expect(answer(sites.method_sites("C", :other, :singleton))).to eq([:whole, [["def", "def other = 1", "other"]]])
      expect(sites.method_sites("C", :other, :instance).status).to eq(:absent)
    end

    it "answers `:absent` for a key no bundle records" do
      expect(answer(project("class C; end\n").sites.method_sites("C", :greet, :instance))).to eq([:absent, []])
    end

    # d6b — the handle keeps the file's last `def`; the rows keep both, and a possible slot waits.
    it "yields every `def` row of a conditional definition, and waits for the member reader" do
      sites = witness("conditional_defs").sites
      found = sites.method_sites("C", :greet, :instance)
      expect(found.status).to eq(:member_reader)
      expect(read_back(found.sites).map(&:first)).to eq(%w[def def])
      expect(read_back(found.sites).map { |row| row[1] }.uniq.size).to eq(2)
    end

    # D2 — the handle of the key names the aliased `def`, so the rows of the key's own `def` are not its answer.
    it "has no `def`-only site set once `alias_method` took the key" do
      expect(answer(witness("def_then_alias").sites.method_sites("C", :greet, :instance))).to eq([:member_reader, []])
    end

    it "keeps the `def` that follows an `alias_method` of the same name" do
      found = witness("D3_alias_then_def").sites.method_sites("C", :greet, :instance)
      expect(answer(found)).to eq([:whole, [["def", "def greet = :c", "greet"]]])
    end

    it "waits for the member reader where an `attr_*` or a `define_method` records the key" do
      project = project("class C\n  def greet = :c\n  attr_reader :greet\n  attr_reader :name\n  " \
                        "def run = 1\n  define_method(:run) { 2 }\nend\n")
      sites = project.sites
      expect(answer(sites.method_sites("C", :greet,
                                       :instance))).to eq([:member_reader, [["def", "def greet = :c", "greet"]]])
      expect(answer(sites.method_sites("C", :name, :instance))).to eq([:member_reader, []])
      expect(sites.method_sites("C", :run, :instance).status).to eq(:member_reader)
    end

    it "waits for the member reader on the singleton side where an `attr_*` records the key too" do
      project = project("class C\n  def self.greet = 1\n  class << self; attr_reader :greet; end\nend\n")
      expect(answer(project.sites.method_sites("C", :greet, :singleton)))
        .to eq([:member_reader, [["def", "def self.greet = 1", "greet"]]])
    end

    # The `def` is what Ruby calls and the slot is certain, but the member's line is a site of the key too.
    it "waits for the member reader where a member definer of the key stands before the `def`" do
      sources = {
        "attr_reader" => "class C\n  attr_reader :greet\n  def greet = 1\nend\n",
        "attr_writer" => "class C\n  attr_writer :greet\n  def greet=(value)\n    @greet = value\n  end\nend\n",
        "attr_accessor, reopened" => "class C\n  attr_accessor :greet\nend\nclass C\n  def greet = 1\nend\n",
        "attr in class << self" => "class C\n  class << self; attr_reader :greet; end\n  def greet = 1\nend\n",
        "Struct member" => "C = Struct.new(:greet) do\n  def greet = 1\nend\n",
        "Struct subclass" => "class C < Struct.new(:greet)\n  def greet = 1\nend\n",
        "Data member" => "C = Data.define(:greet) do\n  def greet = 1\nend\n"
      }
      found = sources.transform_values do |source|
        name = source.include?("greet=") ? :greet= : :greet
        project(source).sites.method_sites("C", name, :instance).then { |key| [key.status, key.sites.size] }
      end
      expect(found).to eq(sources.transform_values { [:member_reader, 1] })
    end

    it "keeps a `def` whole beside an `attr_*` of the name in another class of the file" do
      project = project("class Other\n  attr_reader :greet\nend\nclass C\n  attr_reader :name\n  def greet = 1\nend\n")
      expect(project.sites.method_sites("C", :greet, :instance).status).to eq(:whole)
    end

    # `extend self` copies the instance `def` to the singleton side in the fold, and no file's rows hold the copy.
    # `Reflection.method_definers` names the singleton key; the `def` is the instance key's site.
    it "answers the singleton key of an `extend self` module `:absent`, and its `def` under the instance key" do
      project = project("module U\n  extend self\n  def greet = 1\nend\n")
      definers = Rigor::Reflection.method_definers("U", :greet, kind: :singleton, scope: project.scope)
      sites = project.sites
      expect([definers.targets.map(&:to_s), sites.method_sites("U", :greet, :singleton).status,
              answer(sites.method_sites("U", :greet, :instance))])
        .to eq([["U.greet"], :absent, [:whole, [["def", "def greet = 1", "greet"]]]])
      expect(project.scope.singleton_extends_of("U")).to include("U")
    end

    it "waits for the member reader where a named `module_function` copies the `def`" do
      project = project("module Fmt\n  def label = 'one'\n  module_function :label\n  def label = 2\nend\n")
      sites = project.sites
      expect(answer(sites.method_sites("Fmt", :label, :singleton)))
        .to eq([:member_reader, [["def", "def label = 'one'", "label"]]])
    end

    it "reads both sides of a `def` under a bare `module_function`" do
      sites = project("module Shell\n  module_function\n  def quote = 1\nend\n").sites
      expect(%i[instance singleton].map do |side|
        sites.method_sites("Shell", :quote, side).status
      end).to eq(%i[whole whole])
    end

    describe "the contributor rule" do
      let(:two_files) do
        project("a.rb" => "class C\n  def greet = :a\nend\n", "b.rb" => "class C\n  def greet = :b\nend\n")
      end

      it "answers the sites of every file that records the key, by path and offset" do
        found = two_files.sites.method_sites("C", :greet, :instance)
        expect(answer(found)).to eq([:whole, [["def", "def greet = :a", "greet"], ["def", "def greet = :b", "greet"]]])
        expect(found.sites.map { |site| File.basename(site.path) }).to eq(%w[a.rb b.rb])
      end

      it "holds no site when one contributing file yields none" do
        sites = tampered(two_files, "b.rb", "C", :greet) { |row| row.tap { row[3] = ["Other"] } }
        expect(answer(sites.method_sites("C", :greet, :instance))).to eq([:unrecoverable, []])
      end

      it "counts a file that records the key by an `attr_*` alone" do
        project = project("a.rb" => "class C\n  def greet = :a\nend\n",
                          "b.rb" => "class C\n  attr_reader :greet\nend\n")
        found = project.sites.method_sites("C", :greet, :instance)
        expect(answer(found)).to eq([:member_reader, [["def", "def greet = :a", "greet"]]])
      end
    end

    describe "the strict read" do
      let(:twins) do
        project("module A\n  def greet = 1\nend\nmodule B\n  def greet = 1\nend\n")
      end

      def handle(project, owner)
        project.fold.bundles.fetch(project.path("a.rb")).fetch(:def_nodes).fetch(owner).fetch(:greet)
      end

      # Two identical `def`s share a fingerprint (it is taken from the `def`'s own source), so the nesting is
      # what tells them apart.
      it "drops a handle whose nesting differs, although the name and the fingerprint are the node's" do
        expect(handle(twins, "A")[2]).to eq(handle(twins, "B")[2])
        other = handle(twins, "B")
        sites = tampered(twins, "a.rb", "A", :greet) { |row| [other[0], row[1], row[2], row[3]] }
        expect(answer(sites.method_sites("A", :greet, :instance))).to eq([:unrecoverable, []])
        expect(twins.sites.method_sites("A", :greet, :instance).status).to eq(:whole)
      end

      it "drops a handle whose fingerprint differs" do
        sites = tampered(twins, "a.rb", "A", :greet) { |row| row.tap { row[2] = "0" * 64 } }
        expect(sites.method_sites("A", :greet, :instance).status).to eq(:unrecoverable)
      end

      it "drops a handle whose node id names another `def`, with no fallback by name" do
        project = project("class C\n  def greet = 1\n  def other = 2\nend\n")
        other = project.fold.bundles.fetch(project.path("a.rb")).fetch(:def_nodes).fetch("C").fetch(:other)
        sites = tampered(project, "a.rb", "C", :greet) { |row| [other[0], row[1], row[2], row[3]] }
        expect(sites.method_sites("C", :greet, :instance).status).to eq(:unrecoverable)
      end

      it "drops a handle whose node id names no `def`" do
        sites = tampered(twins, "a.rb", "A", :greet) { |row| row.tap { row[0] = 1 } }
        expect(sites.method_sites("A", :greet, :instance).status).to eq(:unrecoverable)
      end
    end

    describe "the bytes read" do
      let(:project_on_disk) { project("class C\n  def greet = :c\nend\n") }

      it "answers `:moved` when the file's bytes moved after the fold" do
        sites = project_on_disk.sites
        File.write(project_on_disk.path("a.rb"), "\nclass C\n  def greet = :c\nend\n")
        expect(answer(sites.method_sites("C", :greet, :instance))).to eq([:moved, []])
      end

      it "answers `:moved` when the file is gone" do
        sites = project_on_disk.sites
        File.delete(project_on_disk.path("a.rb"))
        expect(sites.method_sites("C", :greet, :instance).status).to eq(:moved)
      end

      # The request scope memoises `Cache::FileDigest.hexdigest` by path, so a digest taken from it would still
      # be the fold's after the bytes moved.
      it "hashes the bytes in hand, not the digest a run memoised for the path" do
        path = project_on_disk.path("a.rb")
        Rigor::Cache::FileDigest.with_run do
          memoised = Rigor::Cache::FileDigest.hexdigest(path)
          File.write(path, "class C\n  def greet = :moved\nend\n")
          expect(Rigor::Cache::FileDigest.hexdigest(path)).to eq(memoised)
          expect(project_on_disk.sites.method_sites("C", :greet, :instance).status).to eq(:moved)
        end
      end

      it "answers `:moved` for an open buffer whose bytes are not the ones the fold read" do
        sites = project_on_disk.sites(source: ->(_path) { "class C\n  def greet = :edited\nend\n" })
        expect(sites.method_sites("C", :greet, :instance).status).to eq(:moved)
      end

      it "reads the buffer's bytes for the file a fold read through a buffer" do
        path = project_on_disk.path("a.rb")
        edited = "class C\n\n  def greet = :edited\nend\n"
        physical = File.join(project_on_disk.dir, "buffer")
        File.write(physical, edited)
        buffer = Rigor::Analysis::BufferBinding.new(logical_path: path, physical_path: physical)
        fold = Rigor::Protection::DiscoverySeed.fold_for_buffer(paths: [path], bundles: project_on_disk.fold.bundles,
                                                                buffer: buffer)
        sites = described_class.for_fold(fold, source: ->(asked) { asked == path ? edited : nil })
        site = sites.method_sites("C", :greet, :instance).sites.first
        expect([site.digest, edited.byteslice(site.range[0]...site.range[1])])
          .to eq([Digest::SHA256.hexdigest(edited), "def greet = :edited"])
        expect(described_class.for_fold(fold).method_sites("C", :greet, :instance).status).to eq(:moved)
      end

      it "parses a file once per reader" do
        sites = project_on_disk.sites
        allow(Prism).to receive(:parse).and_call_original
        2.times { sites.method_sites("C", :greet, :instance) }
        sites.header_sites("C")
        expect(Prism).to have_received(:parse).once
      end
    end

    describe "a top-level `def` (#3595 F3)" do
      it "is read under `Object`, with a `class Object` body's `def`" do
        project = project("a.rb" => "def greet = :top\n", "b.rb" => "class Object\n  def greet = :object\nend\n")
        found = project.sites.method_sites("Object", :greet, :instance)
        expect(answer(found)).to eq([:whole,
                                     [["def", "def greet = :top", "greet"], ["def", "def greet = :object", "greet"]]])
        expect(project.sites.method_sites("Object", :greet, :singleton).status).to eq(:absent)
      end
    end

    it "reads a class a compact header re-anchors under the name the fold keys it by" do
      project = project("class Outer; end\nmodule Wrap\n  class Outer::Leaf\n    def greet = 1\n  end\nend\n")
      expect(project.fold.renames).to eq("Wrap::Outer::Leaf" => "Outer::Leaf")
      sites = project.sites
      expect(sites.method_sites("Outer::Leaf", :greet, :instance).status).to eq(:whole)
      expect(sites.method_sites("Wrap::Outer::Leaf", :greet, :instance).status).to eq(:absent)
      expect(read_back(sites.header_sites("Outer::Leaf").sites).map(&:last)).to eq(["Outer::Leaf"])
    end
  end

  describe "#ownerless" do
    def summary(ownerless)
      { blocks: ownerless.block_definitions.map { |block| [block.owners.map(&:to_s), read_back([block.site])] },
        unattributed: read_back(ownerless.unattributed), member_rows: ownerless.member_rows,
        unread: ownerless.unread.map { |path| File.basename(path) }, placed: ownerless.placed? }
    end

    it "is empty for a name every `def` of which has an owner" do
      expect(summary(project("class C\n  def greet = 1\nend\ndef greet = 2\n").sites.ownerless(:greet)))
        .to eq(blocks: [], unattributed: [], member_rows: false, unread: [], placed: true)
    end

    # h1, h2, h4 — a `def` in a helper's `class_eval`, in a hook's `class_eval`, in a `Module.new` block.
    it "yields the unattributed `def` of each red-team fixture, from whichever file holds it" do
      found = %w[h1 h2 h4 ty2_singleton_def].to_h do |id|
        ownerless = witness(id).sites.ownerless(:greet)
        [id, [read_back(ownerless.unattributed).map do |row|
          row[1]
        end, ownerless.block_definitions.size, ownerless.placed?]]
      end
      expect(found).to eq("h1" => [["def greet = :helper"], 0, false], "h2" => [["def greet = :hook"], 0, false],
                          "h4" => [["def greet = :anonymous"], 0, false],
                          "ty2_singleton_def" => [["def y.greet = :own"], 0, false])
    end

    # h3 — `included do def greet`: the handle files it under the module, and it lands on the includer.
    it "yields the block definition of an `included do` block, with the key its handle names" do
      expect(summary(witness("h3").sites.ownerless(:greet)))
        .to eq(blocks: [[["Blk#greet"], [["block_def", "def greet = :block", "greet"]]]], unattributed: [],
               member_rows: false, unread: [], placed: true)
    end

    it "places a `def` of `prepended do` and of `class_methods do`" do
      project = project(<<~RUBY)
        module Conc
          extend ActiveSupport::Concern
          prepended do
            def greet = 1
          end
          class_methods do
            def build = 2
          end
        end
      RUBY
      sites = project.sites
      expect(sites.ownerless(:greet).block_definitions.flat_map(&:owners).map(&:to_s)).to eq(["Conc#greet"])
      expect(sites.ownerless(:build).block_definitions.flat_map(&:owners).map(&:to_s))
        .to eq(["Conc::ClassMethods#build", "Conc#build"])
    end

    # Fails closed: only a concern's own three blocks place a `def`. Any other block may run on any class.
    it "leaves a `def` unattributed in every block that is not a concern block's direct statement" do
      bodies = {
        "no extend" => "module M\n  included do\n    def greet = 1\n  end\nend\n",
        "another extend" => "module M\n  extend Other::Concern\n  included do\n    def greet = 1\n  end\nend\n",
        "a DSL block" => "class K\n  extend ActiveSupport::Concern\n  configure do\n    def greet = 1\n  end\nend\n",
        "nested in the block" => "module M\n  extend ActiveSupport::Concern\n  included do\n    " \
                                 "other.class_eval { def greet = 1 }\n  end\nend\n",
        "a receiver" => "module M\n  extend ActiveSupport::Concern\n  x.included do\n    def greet = 1\n  end\nend\n",
        "an argument" => "module M\n  extend ActiveSupport::Concern\n  included(K) do\n    def greet = 1\n  end\nend\n",
        "a class" => "class M\n  extend ActiveSupport::Concern\n  included do\n    def greet = 1\n  end\nend\n",
        "an iterator in the block" => "module M\n  extend ActiveSupport::Concern\n  included do\n    " \
                                      "[1].each { def greet = 1 }\n  end\nend\n",
        "a block with a rescue" => "module M\n  extend ActiveSupport::Concern\n  included do\n    def greet = 1\n  " \
                                   "rescue StandardError\n    nil\n  end\nend\n",
        "a def in a def" => "class K\n  def setup\n    def greet = 1\n  end\nend\n",
        "the extend in a nested module" => "module M\n  module N\n    extend ActiveSupport::Concern\n  end\n  " \
                                           "included do\n    def greet = 1\n  end\nend\n"
      }
      found = bodies.transform_values do |source|
        ownerless = project(source).sites.ownerless(:greet)
        [ownerless.block_definitions.size, ownerless.unattributed.size, ownerless.placed?]
      end
      expect(found).to eq(bodies.transform_values { [0, 1, false] })
    end

    it "leaves an earlier block `def` the handle no longer names unattributed" do
      project = project("module M\n  extend ActiveSupport::Concern\n  included do\n    def greet = 1\n  end\n  " \
                        "included do\n    def greet = 2\n  end\nend\n")
      ownerless = project.sites.ownerless(:greet)
      expect([read_back(ownerless.block_definitions.map(&:site)).map { |row| row[1] },
              read_back(ownerless.unattributed).map { |row| row[1] }]).to eq([["def greet = 2"], ["def greet = 1"]])
    end

    it "reports a literal `define_method` or `alias_method` of the name as a member row" do
      expected = { "define_method(:greet) { 1 }" => [true, false], "alias_method :greet, :other" => [true, false],
                   "alias_method :other, :greet" => [false, true], "def other = 1" => [false, true] }
      found = expected.to_h do |body, _|
        ownerless = project("class C\n  #{body}\nend\n").sites.ownerless(:greet)
        [body, [ownerless.member_rows, ownerless.placed?]]
      end
      expect(found).to eq(expected)
    end

    it "names a file holding such a row whose bytes moved, and only such a file" do
      project = witness("h1")
      sites = project.sites
      project.paths.each { |path| File.write(path, "#{File.read(path)}\n") }
      expect(summary(sites.ownerless(:greet))).to eq(blocks: [], unattributed: [], member_rows: false, unread: ["b.rb"],
                                                     placed: false)
    end
  end

  describe "#block_definers" do
    let(:project_with_block) do
      project(<<~RUBY)
        module Blk
          extend ActiveSupport::Concern
          included do
            def greet = :block
            def self.build = :block
          end
        end
        module Mid; def greet = :mid; end
        class C; include Blk; include Mid; end
        class Sub < C; end
        class Other; def greet = :other; end
      RUBY
    end

    it "names the block's key for a class whose chain holds the module, on either side, and for no other" do
      sites = project_with_block.sites
      scope = project_with_block.scope
      found = %w[C Sub Other Blk].to_h do |klass|
        [klass, %i[greet build].map { |name| sites.block_definers(klass, name, scope: scope).map(&:to_s) }]
      end
      expect(found).to eq("C" => [["Blk#greet"], ["Blk::<included>#build"]],
                          "Sub" => [["Blk#greet"], ["Blk::<included>#build"]],
                          "Other" => [[], []], "Blk" => [["Blk#greet"], []])
    end
  end

  # No walk files a concern block's `def` under the concern's singleton side, or under a module the chain holds as
  # external (a concern whose bodies record no method, #3282), today. Both readings are kept for the day one does,
  # and pinned here on a bundle with the row added by hand.
  describe "#block_definers on rows no walk writes today" do
    let(:concern_project) do
      project("module M\n  extend ActiveSupport::Concern\n  included do\n    def self.build = 1\n  end\nend\n" \
              "class Base; def self.build = 0; end\nclass C < Base; include M; end\n")
    end

    def with_row(project, table)
      path = project.path("a.rb")
      bundle = project.fold.bundles.fetch(path)
      row = bundle.fetch(:def_nodes).fetch("M::<included>").fetch(:build)
      added = bundle.merge(table => (bundle[table] || {}).merge("M" => { build: row }))
      described_class.new(bundles: { path => added }, renames: {}, discovery: project.fold.discovery)
    end

    it "reads a key the handle files under the singleton side" do
      sites = with_row(concern_project, :singleton_def_nodes)
      expect(sites.ownerless(:build).block_definitions.flat_map(&:owners).map(&:to_s))
        .to eq(["M::<included>#build", "M.build"])
    end

    it "finds a concern the chain holds as an external entry under the name the project declares" do
      chain = Rigor::Scope::ResolutionChain.for(concern_project.scope, "C", :instance, :methods)
      expect(chain.entries.map { |entry| entry.external? && entry.declared_name(concern_project.scope) })
        .to eq([false, "M", false])
      sites = with_row(concern_project, :def_nodes)
      expect(sites.block_definers("C", :build, scope: concern_project.scope).map(&:to_s))
        .to eq(["M::<included>#build", "M#build"])
    end
  end

  describe "#block_definers on a chain cut at its budget" do
    # The cut may hide the concern while its includer sits ahead of the hit, so nothing proves the block's `def`
    # lands elsewhere.
    it "names every block definition of the name, and withholds `closed?`" do
      project = project("#{DefinitionWitnessFixtures::CHAIN_OF_102}class K101; def near = 1; end\n" \
                        "module Far\n  extend ActiveSupport::Concern\n  included do\n    def near = 2\n  end\nend\n")
      sites = project.sites
      expect(sites.block_definers("K101", :near, scope: project.scope).map(&:to_s)).to eq(["Far#near"])
      expect(sites.block_definers("K0", :near, scope: project.scope)).to eq([])
      definers = %w[K101 K0].map do |klass|
        found = Rigor::Reflection.method_definers(klass, :near, kind: :instance, scope: project.scope, sites: sites)
        [found.known?, found.closed?]
      end
      expect(definers).to eq([[true, false], [false, false]])
    end
  end

  describe "Reflection.method_definers with the site reader" do
    def verdicts(project, klass, name = :greet, side = :instance)
      by_name = Rigor::Reflection.method_definers(klass, name, kind: side, scope: project.scope)
      by_site = Rigor::Reflection.method_definers(klass, name, kind: side, scope: project.scope, sites: project.sites)
      { known: by_site.known?, by_name: by_name.closed?, by_site: by_site.closed?, unowned: by_site.unowned_def? }
    end

    let(:concern) do
      "module Blk\n  extend ActiveSupport::Concern\n  included do\n    def greet = :block\n  end\nend\n"
    end

    # The block's `def` lands on every includer, and a mixin the chain does not record (#3606) leaves the includer's
    # chain without the concern. So a concern that is on no chain of the class withholds as one that is.
    it "withholds `closed?` for a concern block's `def` although no chain of the class holds the concern" do
      mixins = ["", "[Other].each { |k| k.include(Blk) }", "Object.const_get(:Other).include(Blk)",
                "Blk.send(:append_features, Other)", "klass = Other\nklass.include Blk",
                "def apply(k) = k.include(Blk)\napply(Other)", "Other.method(:include).call(Blk)"]
      found = mixins.to_h do |mixin|
        project = project("#{concern}class Other; def greet = :other; end\n#{mixin}\n")
        [mixin, verdicts(project, "Other").slice(:by_name, :by_site, :unowned)]
      end
      expect(found).to eq(mixins.to_h { |mixin| [mixin, { by_name: false, by_site: false, unowned: true }] })
    end

    # The includer's own `def` is the chain's first hit and Ruby calls the block's: `Mid` answers ahead in the
    # tables, the block's `def` lands on `C` itself.
    it "withholds `closed?` where the concern is an entry of the class's chain, wherever it sits" do
      project = project("#{concern}module Mid; def greet = :mid; end\nclass C; include Blk; include Mid; end\n" \
                        "class Sub < C; end\n")
      expect(%w[C Sub].map { |klass| verdicts(project, klass).slice(:known, :by_site) })
        .to eq([{ known: true, by_site: false }, { known: true, by_site: false }])
      expect(Rigor::Reflection.method_definers("C", :greet, kind: :instance, scope: project.scope)
                              .targets.map(&:to_s)).to eq(["Mid#greet"])
    end

    it "withholds `closed?` for a `def self.x` of an `included do` block on the includer's singleton side" do
      project = project("module Blk\n  extend ActiveSupport::Concern\n  included do\n    def self.build = 1\n  end\n" \
                        "end\nclass Base; def self.build = 0; end\nclass C < Base; include Blk; end\n" \
                        "class Other; def self.build = 2; end\n")
      expect(%w[C Other].map { |klass| verdicts(project, klass, :build, :singleton).slice(:unowned, :by_site) })
        .to eq([{ unowned: true, by_site: false }, { unowned: true, by_site: false }])
    end

    it "withholds `closed?` for every class while a `def` of the name may land anywhere" do
      unplaced = {
        "a DSL block" => "class K\n  def self.patch(&body) = Other.class_eval(&body)\n  patch do\n    " \
                         "def greet = :patched\n  end\nend\n",
        "a block with no concern" => "module M\n  included do\n    def greet = 1\n  end\nend\n",
        "a literal define_method" => "class K\n  define_method(:greet) { 1 }\nend\n",
        "a singleton def on a local" => "x = Object.new\ndef x.greet = 1\n"
      }
      found = unplaced.transform_values do |source|
        verdicts(project("a.rb" => "class Other; def greet = :other; end\n", "b.rb" => source), "Other")
          .slice(:known, :by_site)
      end
      expect(found).to eq(unplaced.transform_values { { known: true, by_site: false } })
    end

    it "withholds `closed?` when a file holding a block `def` of the name moved under the read" do
      project = project("a.rb" => "class Other; def greet = :other; end\n",
                        "b.rb" => "#{concern}class C; include Blk; end\n")
      sites = project.sites
      File.write(project.path("b.rb"), "# moved\n#{File.read(project.path('b.rb'))}")
      definers = Rigor::Reflection.method_definers("Other", :greet, kind: :instance, scope: project.scope, sites: sites)
      expect([definers.known?, definers.closed?, definers.unowned_def?]).to eq([true, false, true])
    end

    it "never closes a set the `:site` read does not know" do
      project = project("class Base; def greet = 1; end\nclass C < Base; include Unknown; end\n")
      expect(verdicts(project, "C")).to eq(known: false, by_name: false, by_site: false, unowned: false)
    end

    it "files the name edge of its read of every file's rows" do
      project = project(concern)
      sites = project.sites
      record = Rigor::Analysis::DependencyRecorder.record_for("/consumer.rb") do
        Rigor::Reflection.send(:unplaced_def?, :greet, sites)
      end
      expect(record.missing.to_a).to eq(["defines:greet"])
    end
  end

  describe "Reflection.implicit_tail_definers (#3595 F3)" do
    it "names `Object` for a top-level `def`, and `Object` and `Kernel` for a `def` in their bodies" do
      project = project("def helper = 1\nclass Object; def patched = 2; end\nmodule Kernel; def kern = 3; end\n" \
                        "class C; def run = helper; end\n")
      found = %i[helper patched kern run nope].to_h do |name|
        [name, Rigor::Reflection.implicit_tail_definers(name, scope: project.scope).map(&:to_s)]
      end
      expect(found).to eq(helper: ["Object#helper"], patched: ["Object#patched"], kern: ["Kernel#kern"], run: [],
                          nope: [])
    end

    # The candidate set holds neither: the chain ends before `Object`, and a top-level `def` is in no chain table.
    it "is what a reader consults where the set is `:absent` or reaches the implicit tail" do
      project = project("def helper = 1\nclass Object; def to_s = 'o'; end\nclass C; end\n")
      sets = %i[helper to_s].to_h do |name|
        definers = Rigor::Reflection.method_definers("C", name, kind: :instance, scope: project.scope)
        [name, [definers.targets, definers.candidate_set.declined, definers.candidate_set.implicit_tail]]
      end
      expect(sets).to eq(helper: [[], :absent, false], to_s: [[], :implicit_object, true])
      sites = project.sites
      found = %i[helper to_s].map do |name|
        id = Rigor::Reflection.implicit_tail_definers(name, scope: project.scope).first
        answer(sites.method_sites(id.owner, id.name, id.side))
      end
      expect(found).to eq([[:whole, [["def", "def helper = 1", "helper"]]],
                           [:whole, [["def", "def to_s = 'o'", "to_s"]]]])
    end
  end

  describe "#header_sites" do
    it "answers every header of every declaring file, a superclass clause marked" do
      project = project("a.rb" => "module Ns\n  class C < Base\n  end\nend\n",
                        "b.rb" => "class Ns::C\nend\nmodule Ns; end\n")
      sites = project.sites
      expect(answer(sites.header_sites("Ns::C")))
        .to eq([:whole, [["superclass_header", "class C < Base\n  end", "C"], ["header", "class Ns::C\nend", "Ns::C"]]])
      expect(read_back(sites.header_sites("Ns").sites).map(&:last)).to eq(%w[Ns Ns])
      expect(sites.header_sites("Nope").status).to eq(:absent)
    end

    it "answers the constant write that creates a class" do
      project = project("module Ns\n  Point = Struct.new(:x)\nend\nNs::Pair = Data.define(:a)\n")
      sites = project.sites
      expect(answer(sites.header_sites("Ns::Point"))).to eq([:whole,
                                                             [["constant_write", "Point = Struct.new(:x)", "Point"]]])
      expect(answer(sites.header_sites("Ns::Pair")))
        .to eq([:whole, [["constant_write", "Ns::Pair = Data.define(:a)", "Ns::Pair"]]])
    end

    it "answers `:moved` when a declaring file's bytes moved" do
      project = project("a.rb" => "class C; end\n", "b.rb" => "class C; end\n")
      sites = project.sites
      File.write(project.path("b.rb"), "class C; end # moved\n")
      expect(answer(sites.header_sites("C"))).to eq([:moved, []])
    end
  end

  describe "#concern_shaped? (ADR-119 A7)" do
    def shaped?(files, name) = project(files).sites.concern_shaped?(name)

    # In the shape of mastodon's `Api::ErrorHandling`, `Api::ContentSecurityPolicy`, `Paginable` and
    # `Account::Associations`: the four concerns behind the 319 R3 calls of the design record.
    let(:mastodon_shaped) do
      {
        "Api::ErrorHandling" => <<~RUBY,
          module Api; end
          module Api::ErrorHandling
            extend ActiveSupport::Concern

            included do
              rescue_from ActiveRecord::RecordInvalid do |e|
                render json: { error: e.to_s }, status: 422
              end
              rescue_from(ActiveRecord::RecordNotFound) { render json: { error: 'missing' }, status: 404 }
            end
          end
        RUBY
        "Api::ContentSecurityPolicy" => <<~RUBY,
          module Api
            module ContentSecurityPolicy
              extend ::ActiveSupport::Concern

              included do
                content_security_policy do |policy|
                  policy.default_src :none
                end
              end
            end
          end
        RUBY
        "Paginable" => <<~RUBY,
          module Paginable
            extend ActiveSupport::Concern

            MAX_LIMIT = 40
            ORDERS = %i[asc desc].freeze

            included do
              scope :paginate_by_max_id, ->(limit, max_id = nil) { order(id: :desc).limit(limit) }
            end

            class_methods do
              self
            end
          end
        RUBY
        "Account::Associations" => <<~RUBY
          class Account; end
          module Account::Associations
            extend ActiveSupport::Concern

            included do
              has_many :statuses, inverse_of: :account, dependent: :destroy
              belongs_to :moved_to_account, class_name: 'Account', optional: true
            end

            module Scopes
            end

            class Loader
            end
          end
        RUBY
      }
    end

    it "passes four concerns in the shape of mastodon's" do
      concerns = mastodon_shaped
      expect(concerns.to_h { |name, source| [name, shaped?(source, name)] }).to eq(concerns.transform_values { true })
    end

    # r3a (a reopened gem module that only adds a constant), r3c (`delegate`), r3e (a computed `define_method`),
    # r3f (a string `module_eval`).
    it "fails the four red-team bodies" do
      modules = { "r3a" => "GemMod", "r3c" => "Delegating", "r3e" => "Computed", "r3f" => "Greeting" }
      expect(modules.to_h { |id, name| [id, witness(id).sites.concern_shaped?(name)] })
        .to eq("r3a" => false, "r3c" => false, "r3e" => false, "r3f" => false)
    end

    it "passes the witness's project-declared concern" do
      expect(witness("project_declared_concern").sites.concern_shaped?("Handling")).to be(true)
    end

    it "fails closed on any other direct statement" do
      head = "module M\n  extend ActiveSupport::Concern\n"
      statements = [
        "delegate :greet, to: :owner", "attr_reader :greet", "def greet = 1", "include Other", "extend Other",
        "extend ActiveSupport::Concern, Other", "extend(ActiveSupport::Concern) { }", "included",
        "included(&HOOK)", "included(K) { }", "x.included { }",
        "class << self; end", "private", "module_eval 'def greet; end'", "X = define_method(:greet) { 1 }",
        "X = (def greet = 1)", "X = M.send(:define_method, :greet) { 1 }", "X = self", "X ||= 1", "Other::X = 1",
        "X = Class.new { include M }", "@count = 0", "greet", "if ENV['Q']\n    X = 1\n  end"
      ]
      found = statements.to_h { |statement| [statement, shaped?("#{head}  #{statement}\nend\n", "M")] }
      expect(found).to eq(statements.to_h { |statement| [statement, false] })
      expect(shaped?("#{head}  X = [1, 'a', :b, Other.build(2)].freeze\nend\n", "M")).to be(true)
    end

    it "fails closed on a body with a `rescue`, and on a class" do
      expect(shaped?("module M\n  extend ActiveSupport::Concern\nrescue StandardError\n  nil\nend\n", "M")).to be(false)
      expect(shaped?("module M\n  extend ActiveSupport::Concern\nend\n", "M")).to be(true)
      rescued = "module M\n  helper :greet\nrescue StandardError\n  nil\nend\n"
      expect(shaped?({ "a.rb" => "module M\n  extend ActiveSupport::Concern\nend\n", "b.rb" => rescued },
                     "M")).to be(false)
    end

    it "needs the `extend` in some body, and every body in shape, across files" do
      extend_body = "module M\n  extend ActiveSupport::Concern\nend\n"
      expect(shaped?({ "a.rb" => extend_body, "b.rb" => "module M\n  LIMIT = 1\nend\n" }, "M")).to be(true)
      expect(shaped?({ "a.rb" => "module M\n  LIMIT = 1\nend\n", "b.rb" => "module M\nend\n" }, "M")).to be(false)
      expect(shaped?({ "a.rb" => extend_body, "b.rb" => "module M\n  helper :x\nend\n" }, "M")).to be(false)
      expect(shaped?("#{extend_body}module M\n  helper :x\nend\n", "M")).to be(false)
    end

    it "fails closed for a name no file declares, a constant-write declaration and a moved file" do
      expect(shaped?("module M\n  extend ActiveSupport::Concern\nend\n", "Nope")).to be(false)
      expect(shaped?("M = Module.new { extend ActiveSupport::Concern }\n", "M")).to be(false)
      project = project("module M\n  extend ActiveSupport::Concern\nend\n")
      sites = project.sites
      File.write(project.path("a.rb"), "module M\n  extend ActiveSupport::Concern\nend\n\n")
      expect(sites.concern_shaped?("M")).to be(false)
    end
  end

  describe "parity with the bundles" do
    # Every key a bundle holds a `def` handle for reads back strictly as a `def` of that name, and the headers
    # the reader finds are the classes the bundle declares, over Rigor's own `lib/` and the integration fixtures.
    def handle_keys(bundle)
      { instance: bundle[:def_nodes], singleton: bundle[:singleton_def_nodes] }.flat_map do |side, table|
        table.flat_map { |owner, rows| rows.filter_map { |name, row| [owner, name, side] if row[1] == name.to_s } }
      end
    end

    def unread_keys(sites, keys)
      keys.reject do |owner, name, side|
        found = sites.method_sites(owner == "<toplevel>" ? "Object" : owner, name, side)
        %i[whole member_reader].include?(found.status) &&
          found.sites.any? { |site| %i[def block_def].include?(site.mechanism) }
      end
    end

    def mismatches(paths)
      bundles = Rigor::Protection::DiscoverySeed.bundles(paths: paths)
      counts = { files: bundles.size, keys: 0, headers: 0 }
      wrong = bundles.flat_map do |path, bundle|
        sites = described_class.new(bundles: { path => bundle }, discovery: Rigor::Scope::DiscoveryIndex::EMPTY)
        keys = handle_keys(bundle)
        counts[:keys] += keys.size
        counts[:headers] += bundle[:classes].size
        headers = bundle[:classes].keys.reject { |name| sites.header_sites(name).status == :whole }
        (unread_keys(sites, keys) + headers).map { |key| [path, key] }
      end
      [counts, wrong]
    end

    it "holds over lib/" do
      counts, wrong = mismatches(Dir[File.expand_path("../../../lib/**/*.rb", __dir__)])
      expect(wrong).to eq([])
      expect(counts.values_at(:files, :keys, :headers)).to all(be > 500)
    end

    it "holds over the integration fixtures" do
      counts, wrong = mismatches(Dir[File.expand_path("../../integration/fixtures/**/*.rb", __dir__)])
      expect(wrong).to eq([])
      expect(counts.values_at(:files, :keys, :headers)).to all(be > 300)
    end

    it "holds over the definition witness fixtures" do
      wrong = DefinitionWitnessFixtures::ALL.flat_map do |fixture|
        mismatches(project(fixture.files).paths).last.map { |_path, key| [fixture.id, key] }
      end
      expect(wrong).to eq([])
    end
  end

  describe "what the reader may read" do
    # The internal spec's MUST NOT: no position from the first-seen site table or the project-wide def-node slot.
    # The reader takes one file's own rows; the folded tables are another reader's (`DefinerResolution`).
    it "names neither folded def table, nor the resolver that falls back by name" do
      sources = Dir[File.expand_path("../../../lib/rigor/reflection/definition_sites{.rb,/*.rb}", __dir__)]
      expect(sources.size).to eq(4)
      text = sources.map { |path| File.read(path) }.join
      expect(text.scan(/\b(?:discovered_(?:singleton_)?def_(?:nodes|sources)|(?:singleton_)?def_sources)\b/)).to eq([])
      expect(text.scan(/DefNodeResolver|FileDigest/)).to eq([])
      expect(text).to include(":def_nodes", ":singleton_def_nodes")
    end

    it "is not loaded with Reflection, which the engine-free paths load" do
      expect(File.read(File.expand_path("../../../lib/rigor/reflection.rb",
                                        __dir__))).not_to include("definition_sites")
    end
  end

  # A bundle's handles name nodes by Prism's node ids. The server builds its bundles in its own process today; a
  # snapshot written to disk is read back only under the Prism that wrote it.
  describe "the snapshot fingerprint" do
    it "moves with Prism::VERSION" do
      configuration = Rigor::Configuration.new("paths" => ["lib"])
      fingerprint = -> { Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: configuration, roots: ["lib"]) }
      current = fingerprint.call
      expect(current).to match(/\A\h{64}\z/)
      expect(fingerprint.call).to eq(current)
      stub_const("Prism::VERSION", "#{Prism::VERSION}.other")
      expect(fingerprint.call).to match(/\A\h{64}\z/)
      expect(fingerprint.call).not_to eq(current)
    end
  end
end
