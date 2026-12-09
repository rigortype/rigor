# frozen_string_literal: true

require "tmpdir"

require "rigor"
require "rigor/analysis/runner"
require "rigor/configuration"
require "rigor/analysis/incremental_session"

# An unparseable `.rbs` under `signature_paths:` is QUARANTINED so the rest of the RBS env survives (the
# env-build resilience fix). The failure mode that leaves behind is silence: the types the skipped file declared
# are gone, so the run gets QUIETER — which reads as a clean run. The `rbs.coverage.quarantined-signature`
# diagnostic is what makes that visible in every channel (`--format json`, SARIF, CI annotations, the LSP), and
# the `reject-unparseable-signatures` bleeding-edge feature is what turns it into a build failure for a project
# that opts in (ADR-50 WD3 — a new required discipline ships off-by-default, then defaults on at a major).
RSpec.describe "quarantined signature reporting" do
  # The exact shape a sig-gen bug once emitted into a real project: a bare non-identifier record key
  # (`data-contrast:`), which `rbs` rejects with `unexpected record key token`.
  let(:broken_rbs) { "module Acme\n  class Broken\n    def h: () -> { data-contrast: Integer }\n  end\nend\n" }
  let(:valid_rbs) { "module Acme\n  class Widget\n    def size: () -> Integer\n  end\nend\n" }

  def write_project(rbs:)
    FileUtils.mkdir_p("sig")
    File.write(File.join("sig", "acme.rbs"), rbs)
    File.write("app.rb", "x = 1\n")
  end

  def config(bleeding_edge: nil)
    settings = Rigor::Configuration::DEFAULTS.merge(
      "paths" => %w[app.rb], "signature_paths" => %w[sig]
    )
    settings = settings.merge("bleeding_edge" => bleeding_edge) unless bleeding_edge.nil?
    Rigor::Configuration.new(settings)
  end

  def run(configuration)
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[app.rb])
  end

  def quarantine_diagnostics(result)
    result.diagnostics.select { |d| d.rule == "rbs.coverage.quarantined-signature" }
  end

  around do |example|
    Dir.mktmpdir("rigor-quarantine-integration-") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  # The loader's stderr banner is a separate channel (it serves `coverage` / `sig-gen`, which have no diagnostic
  # stream); it is not what these examples are about.
  before { allow_any_instance_of(Rigor::Environment::RbsLoader).to receive(:warn) } # rubocop:disable RSpec/AnyInstance

  it "reports a quarantined signature as a :warning without failing the run" do
    write_project(rbs: broken_rbs)
    result = run(config)

    diagnostics = quarantine_diagnostics(result)
    expect(diagnostics.size).to eq(1)
    expect(diagnostics.first.severity).to eq(:warning)
    expect(diagnostics.first.path).to eq(".rigor.yml")
    expect(diagnostics.first.message).to include("sig/acme.rbs")
    # A warning does not fail the build: an existing green project must not turn red just by upgrading Rigor.
    expect(result.success?).to be(true)
  end

  it "fires nothing when every signature parses" do
    write_project(rbs: valid_rbs)
    expect(quarantine_diagnostics(run(config))).to be_empty
  end

  it "fails the run when the project adopts the reject-unparseable-signatures feature" do
    write_project(rbs: broken_rbs)
    result = run(config(bleeding_edge: true))

    diagnostics = quarantine_diagnostics(result)
    expect(diagnostics.size).to eq(1)
    expect(diagnostics.first.severity).to eq(:error)
    expect(result.success?).to be(false)
  end

  it "is adoptable by feature id alone" do
    write_project(rbs: broken_rbs)
    result = run(config(bleeding_edge: ["reject-unparseable-signatures"]))
    expect(quarantine_diagnostics(result).first.severity).to eq(:error)
  end

  # Issue #3839 — with no `signature_paths:` the loader still reads the conventional `sig/`, and quarantines a
  # broken file there the same way. The row used to be gated on the `signature_paths:` declaration, so only the
  # cold run's stderr banner reported it, and a warm run-result hit or an incremental recheck printed nothing.
  describe "with sig/ auto-discovered" do
    def auto_config
      Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[app.rb]))
    end

    # `[result, served_from_cache]`; a fresh `Store` per call, because a warm run is a second process.
    def cached_run(cache_root)
      store = Rigor::Cache::Store.new(root: cache_root)
      runner = Rigor::Analysis::Runner.new(configuration: auto_config, cache_store: store)
      [guarded_run(runner, %w[app.rb]), runner.instance_variable_get(:@run_served_from_cache)]
    end

    it "reports the quarantined file on a cold run" do
      write_project(rbs: broken_rbs)
      diagnostics = quarantine_diagnostics(run(auto_config))
      expect(diagnostics.size).to eq(1)
      expect(diagnostics.first.message).to include("sig/acme.rbs")
    end

    it "reports it again on a warm run served from the run-result cache" do
      write_project(rbs: broken_rbs)
      cache_root = File.join(Dir.pwd, ".rigor", "cache")
      cold, cold_served = cached_run(cache_root)
      warm, warm_served = cached_run(cache_root)
      expect([cold_served, warm_served]).to eq([false, true])
      expect([quarantine_diagnostics(cold).size, quarantine_diagnostics(warm).size]).to eq([1, 1])
    end

    it "reports it on every --incremental run, the nothing-changed warm one included" do
      write_project(rbs: broken_rbs)
      cache_root = File.join(Dir.pwd, ".rigor", "cache")
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: cache_root)
      fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: auto_config, roots: %w[app.rb])
      runs = Array.new(2) do
        session = Rigor::Analysis::IncrementalSession.new(
          configuration: auto_config, paths: %w[app.rb], cache_store: Rigor::Cache::Store.new(root: cache_root)
        )
        guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
      end
      expect(runs.map(&:last)).to eq([false, true])
      expect(runs.map { |diagnostics, _warm| quarantine_diagnostics_in(diagnostics).size }).to eq([1, 1])
    end

    it "fires nothing when the auto-discovered sig/ parses" do
      write_project(rbs: valid_rbs)
      expect(quarantine_diagnostics(run(auto_config))).to be_empty
    end
  end

  def quarantine_diagnostics_in(diagnostics)
    diagnostics.select { |d| d.rule == "rbs.coverage.quarantined-signature" }
  end
end
