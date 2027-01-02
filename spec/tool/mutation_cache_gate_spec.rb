# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "yaml"

require_relative "../../lib/rigor/analysis/path_expansion"
require_relative "../../tool/mutation_cache_gate"

RSpec.describe MutationCacheGate do
  let(:ok_status) { instance_double(Process::Status, success?: true, exitstatus: 0) }

  def stub_gate_subprocesses(gate, observed)
    allow(gate).to receive(:system) do |*argv, **|
      record_config(observed, argv)
      snapshot = File.join(observed[:cache_path], "incremental", "snapshot.bin")
      FileUtils.mkdir_p(File.dirname(snapshot))
      File.write(snapshot, "snapshot")
      true
    end
    allow(Open3).to receive(:capture3) do |*argv|
      record_config(observed, argv)
      err = if argv.include?("--no-cache")
              "coverage: mutation cache disabled (--no-cache) — re-measured 1 file(s).\n"
            else
              "mutation cache — re-measured 0 file(s), 1 served from cache\n"
            end
      ['{"ok":true}', err, ok_status]
    end
    allow(gate).to receive(:warn)
    allow(gate).to receive(:puts)
  end

  def record_config(observed, argv)
    idx = argv.index("--config")
    path = idx && argv[idx + 1]
    observed[:invocations] << path
    return unless path

    loaded = Rigor::Configuration.load(path)
    observed[:cache_path] = loaded.cache_path
    observed[:configs] << loaded
    observed[:raw_configs] << YAML.safe_load_file(path)
  end

  def write_project_fixture(project)
    sentinel = File.join(project, ".rigor", "cache", "incremental", "snapshot.bin")
    FileUtils.mkdir_p(File.dirname(sentinel))
    File.write(sentinel, "sentinel")
    config = {
      "paths" => ["lib"],
      "exclude" => ["references/**", "lib/skip.rb", "**/vendor/**"],
      "parameter_inference" => true,
      "effects" => false
    }
    File.write(File.join(project, ".rigor.dist.yml"), YAML.dump(config))
    %w[lib/a.rb lib/skip.rb references/r.rb vendor/v.rb].each do |rel|
      full = File.join(project, rel)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, "x = 1\n")
    end
    sentinel
  end

  def expanded_fixture_files(project, loaded)
    roots = %w[lib references vendor].map { |name| File.join(project, name) }
    Dir.chdir(project) do
      Rigor::Analysis::PathExpansion.ruby_files(roots, loaded.exclude_patterns, base: loaded.exclude_base)
    end
  end

  it "runs every arm with an isolated temp config, preserves excludes, and cleans up" do
    Dir.mktmpdir("mutation-cache-gate-spec-") do |raw_project|
      project = File.realpath(raw_project)
      sentinel = write_project_fixture(project)
      observed = { invocations: [], configs: [], raw_configs: [] }
      gate = described_class.new(["--limit", "1", "lib"])
      stub_gate_subprocesses(gate, observed)

      Dir.chdir(project) { expect(gate.run).to eq(0) }

      wrapper_path = observed[:invocations].uniq.first
      expect(wrapper_path).not_to be_nil
      expect(observed[:invocations]).to eq([wrapper_path] * 4)
      expect(File.exist?(File.dirname(wrapper_path))).to be(false)
      expect(File.read(sentinel)).to eq("sentinel")
      expect(gate.send(:config_flags)).to eq([])

      loaded = observed[:configs].first
      expect(loaded.cache_path).to start_with(File.dirname(wrapper_path))
      expect([loaded.parameter_inference, loaded.effects_enabled?]).to eq([true, false])
      expect(observed[:raw_configs].first["includes"]).to eq([File.join(project, ".rigor.dist.yml")])
      expect(expanded_fixture_files(project, loaded)).to eq([File.join(project, "lib/a.rb")])
    end
  end

  it "isolates the cache even when no project configuration file is discovered" do
    Dir.mktmpdir("mutation-cache-gate-noconfig-") do |project|
      observed = { invocations: [], configs: [], raw_configs: [] }
      gate = described_class.new(["--limit", "1", "lib"])
      stub_gate_subprocesses(gate, observed)

      Dir.chdir(project) { expect(gate.run).to eq(0) }

      expect(observed[:invocations].compact.size).to eq(4)
      expect(observed[:raw_configs].first.key?("includes")).to be(false)
      expect(observed[:raw_configs].first.dig("cache", "path")).to eq(observed[:cache_path])
    end
  end
end
