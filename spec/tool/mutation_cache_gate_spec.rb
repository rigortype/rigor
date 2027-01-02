# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "yaml"

require_relative "../../tool/mutation_cache_gate"

RSpec.describe MutationCacheGate do
  it "isolates warm/fill/cold runs into a temporary cache directory and cleans it up" do
    gate = described_class.new(["--limit", "1", "lib/rigor/protection"])
    captured = {}

    gate.send(:with_isolated_config) do
      cache_dir = gate.instance_variable_get(:@cache_dir)
      config_path = gate.instance_variable_get(:@config_path)

      captured[:dir] = File.dirname(config_path)
      captured[:cache_dir] = cache_dir
      captured[:raw] = YAML.safe_load_file(config_path)
      captured[:flags] = gate.send(:config_flags)

      expect(File.exist?(config_path)).to be(true)
      expect(cache_dir).to start_with(captured[:dir])
      expect(captured[:raw].dig("cache", "path")).to eq(cache_dir)
      expect(captured[:raw]["includes"]).to eq([File.expand_path(Rigor::Configuration.discover)])
      expect(captured[:flags]).to eq(["--config", config_path])

      loaded = Rigor::Configuration.load(config_path)
      expect(loaded.cache_path).to eq(cache_dir)
      expect(loaded.parameter_inference).to be(true)
      expect(loaded.effects_enabled?).to be(false)
    end

    expect(File.exist?(captured[:dir])).to be(false)
  end

  it "uses the default configuration path without passing --config outside isolated mode" do
    gate = described_class.new(["lib/rigor/protection"])

    expect(gate.send(:config_flags)).to eq([])
  end
end
