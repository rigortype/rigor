# frozen_string_literal: true

require "tmpdir"
require "fileutils"

require "rigor"
require "rigor/analysis/runner"
require "rigor/analysis/incremental_session"
require "rigor/cache/incremental_snapshot"
require "rigor/configuration"

# Issue #3811 — a virtual (inline-RBS) source the loader drops used to vanish without a word: every annotation in
# the file lost, the run quiet. `rbs.coverage.inline-rbs-dropped` is what makes that visible in every channel, on a
# cold run, a warm run and an incremental empty-closure recheck.
#
# Two routes reach the drop. Route 1: the `rbs-inline` reader renders a `Struct` constant as `class SS < Struct[]`,
# which does not parse, so the whole file's RBS is skipped. Route 2: a `sig/` declares a constant the lib file's
# inline RBS also declares, so the explicit `.rbs` wins and the inline file is dropped for a collision. Both
# examples assert the diagnostic is PRESENT, and the collision one asserts the diagnostic names the file, so an
# absence-only check cannot pass on the failure this spec exists to catch.
RSpec.describe "inline-RBS drop reporting (issue #3811)" do
  let(:rule) { "rbs.coverage.inline-rbs-dropped" }
  # The rbs-inline gem's reader, which renders `Struct.new` as the unparseable `class SS < Struct[]`. The default
  # built-in reader does not, so route 1 needs this named.
  let(:gem_reader) { [{ "gem" => "rigor-rbs-inline", "config" => { "reader" => "rbs-inline" } }] }
  let(:struct_source) do
    "class S\n  F = %i[a]\n  SS = Struct.new(*F)\n  #: () -> Integer\n  def size = 0\nend\nS.new.size\n"
  end
  let(:clean_source) { "class S\n  #: () -> Integer\n  def size = 0\nend\nS.new.size\n" }
  # `Item` is a constant the `sig/` declares, and the lib file's inline RBS declares too: the explicit `.rbs` wins.
  let(:sig_source) { "module M\n  Item: untyped\nend\n" }
  let(:collision_source) { "module M\n  Item = Data.define(:name)\n  #: () -> Integer\n  def self.f = 0\nend\nM.f\n" }

  # A warm run is a second PROCESS in production, so each run gets a fresh store.
  def store_for(dir)
    Rigor::Cache::Store.new(root: File.join(dir, ".rigor", "cache"))
  end

  def run_diagnostics(config, paths)
    guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil), paths).diagnostics
  end

  def dropped(diagnostics)
    diagnostics.select { |d| d.qualified_rule == rule }
  end

  # The loader's stderr banner is a separate channel; these examples are about the diagnostic.
  before { allow_any_instance_of(Rigor::Environment::RbsLoader).to receive(:warn) } # rubocop:disable RSpec/AnyInstance

  around do |example|
    Dir.mktmpdir("rigor-inline-dropped-") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  def write_struct_project
    FileUtils.mkdir_p("lib")
    File.write(File.join("lib", "s.rb"), struct_source)
    Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib/s.rb], "plugins" => gem_reader))
  end

  def write_collision_project
    FileUtils.mkdir_p(%w[sig lib])
    File.write(File.join("sig", "item.rbs"), sig_source)
    File.write(File.join("lib", "m.rb"), collision_source)
    Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge(
        "paths" => %w[lib/m.rb], "signature_paths" => %w[sig], "plugins" => [{ "gem" => "rigor-rbs-inline" }]
      )
    )
  end

  context "when the rbs-inline reader renders text that does not parse (route 1)" do
    it "reports the dropped file as a :warning, anchored at the configuration file" do
      config = write_struct_project
      rows = dropped(run_diagnostics(config, %w[lib/s.rb]))

      expect(rows.size).to eq(1)
      expect(rows.first.severity).to eq(:warning)
      expect(rows.first.path).to eq(".rigor.yml")
      expect(rows.first.message).to include("lib/s.rb")
      expect(rows.first.message).to include("lib/s.rb: the RBS rendered from its annotations does not parse:")
    end

    it "reports it on a warm incremental run, where the environment comes back from the cache" do
      config = write_struct_project
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(Dir.pwd, ".rigor", "cache"))
      fp = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: [Dir.pwd])
      incremental = lambda do
        session = Rigor::Analysis::IncrementalSession.new(configuration: config, paths: [Dir.pwd],
                                                          cache_store: store_for(Dir.pwd))
        guarded_run_incremental(session, snapshot: snapshot, fingerprint: fp)
      end

      cold, = incremental.call
      warm, reused = incremental.call
      expect(reused).to be(true)
      expect(dropped(cold).size).to eq(1)
      expect(dropped(warm).size).to eq(1)
    end

    it "reports nothing for a file whose annotations all parse" do
      FileUtils.mkdir_p("lib")
      File.write(File.join("lib", "s.rb"), clean_source)
      config = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib/s.rb], "plugins" => gem_reader)
      )
      expect(dropped(run_diagnostics(config, %w[lib/s.rb]))).to be_empty
    end
  end

  context "when a name the explicit sig/ already declares collides (route 2)" do
    it "reports the dropped file, naming it and the collision" do
      config = write_collision_project
      rows = dropped(run_diagnostics(config, %w[lib/m.rb]))

      expect(rows.size).to eq(1)
      expect(rows.first.message).to include("lib/m.rb")
      expect(rows.first.message).to include("declares a name another signature source already declares")
    end

    it "reports it on a warm incremental run, where the environment comes back from the cache" do
      config = write_collision_project
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(Dir.pwd, ".rigor", "cache"))
      fp = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: [Dir.pwd])
      incremental = lambda do
        session = Rigor::Analysis::IncrementalSession.new(configuration: config, paths: [Dir.pwd],
                                                          cache_store: store_for(Dir.pwd))
        guarded_run_incremental(session, snapshot: snapshot, fingerprint: fp)
      end

      cold, = incremental.call
      warm, reused = incremental.call
      expect(reused).to be(true)
      expect(dropped(cold).map { |d| d.message.include?("lib/m.rb") }).to eq([true])
      expect(dropped(warm).map { |d| d.message.include?("lib/m.rb") }).to eq([true])
    end
  end
end
