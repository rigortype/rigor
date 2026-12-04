# frozen_string_literal: true

# The verdict of the per-PR engine allocation A/B (`tool/engine_alloc_ab.rb`, issue #1507).
#
# The job is advisory, so the only thing it can get wrong silently is the verdict: a comparison that reads the band
# backwards, or reports an improvement as a regression, still prints a plausible table. Unit test only; requiring
# the script defines {EngineAllocAB} without running an engine (the `$PROGRAM_NAME` guard at its bottom).
require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"

require_relative "../../tool/engine_alloc_ab"

RSpec.describe "tool/engine_alloc_ab.rb (#1507)" do
  def run(allocations, digest = "same")
    { "allocations" => allocations, "wall_s" => 1.0, "diagnostics" => 1, "output_digest" => digest }
  end

  describe ".compare" do
    it "flags a head that allocates more than the band over the base" do
      verdict = EngineAllocAB.compare(run(1_000_000), run(1_011_000), 1.0)
      expect(verdict).to include("delta" => 11_000, "pct" => 1.1, "regressed" => true, "same_output" => true)
    end

    it "does not flag a rise inside the band, nor any improvement" do
      expect(EngineAllocAB.compare(run(1_000_000), run(1_009_000), 1.0)["regressed"]).to be(false)
      expect(EngineAllocAB.compare(run(1_000_000), run(900_000), 1.0)["regressed"]).to be(false)
    end

    it "decides the band on the percentage as printed" do
      verdict = EngineAllocAB.compare(run(1_000_000), run(1_010_040), 1.0)
      expect(verdict).to include("pct" => 1.0, "regressed" => false)
    end

    it "reports when the two engines' outputs differ" do
      expect(EngineAllocAB.compare(run(10, "a"), run(10, "b"), 1.0)["same_output"]).to be(false)
    end
  end

  describe ".summary" do
    let(:revs) { { base: "abc", head: "def", corpus: "abc", target: "lib" } }

    it "states the signed delta and marks a regression" do
      text = EngineAllocAB.summary(revs, run(42_000_000), run(42_600_000),
                                   EngineAllocAB.compare(run(42_000_000), run(42_600_000), 1.0), 1.0)
      expect(text).to include("| head | `def` | 42,600,000 |", "**Δ +600,000 (+1.43%)**", "**Above the band.**")
    end

    it "states an improvement without the regression mark" do
      text = EngineAllocAB.summary(revs, run(42_000_000), run(40_000_000),
                                   EngineAllocAB.compare(run(42_000_000), run(40_000_000), 1.0), 1.0)
      expect(text).to include("**Δ -2,000,000 (-4.76%)**")
      expect(text).not_to include("Above the band")
    end
  end

  describe ".warn_pct" do
    it "reads pr_allocations_pct from the thresholds file" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "thresholds.yml")
        File.write(path, "allocations_pct: 5\npr_allocations_pct: 2.5\n")
        expect(EngineAllocAB.warn_pct(path)).to eq(2.5)
      end
    end

    it "parses the committed thresholds" do
      path = File.expand_path("../../bench/thresholds.yml", __dir__)
      expect(EngineAllocAB.warn_pct(path)).to be_a(Float)
    end

    it "falls back to the default band when the key is absent" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "thresholds.yml")
        File.write(path, "allocations_pct: 5\n")
        expect(EngineAllocAB.warn_pct(path)).to eq(EngineAllocAB::DEFAULT_WARN_PCT)
      end
    end
  end

  describe ".report" do
    let(:revs) { { base: "abc", head: "def", corpus: "abc", target: "lib" } }

    def reported(head_allocations, actions:)
      Dir.mktmpdir do |dir|
        summary = File.join(dir, "summary.md")
        File.write(summary, "earlier\n")
        out = with_env("GITHUB_ACTIONS" => actions) do
          capture_stdout { EngineAllocAB.report(revs, run(1_000_000), run(head_allocations), 1.0, summary) }
        end
        [out, File.read(summary)]
      end
    end

    def with_env(pairs)
      saved = pairs.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
      pairs.each { |key, value| ENV[key] = value }
      yield
    ensure
      saved.each { |key, value| ENV[key] = value }
    end

    def capture_stdout
      original = $stdout
      $stdout = StringIO.new
      yield
      $stdout.string
    ensure
      $stdout = original
    end

    it "appends the table to the summary and warns on CI when the head is above the band" do
      out, summary = reported(1_020_000, actions: "true")
      expect(summary).to start_with("earlier\n### Engine allocations")
      expect(out).to include("::warning title=Engine allocations::The PR's engine allocates +2.00% (+20,000)")
    end

    it "does not warn inside the band, nor off CI" do
      expect(reported(1_005_000, actions: "true").first).not_to include("::warning")
      expect(reported(1_020_000, actions: nil).first).not_to include("::warning")
    end
  end

  # From v0.4.9 `.rigor.dist.yml` turns `parameter_inference` on; a corpus that ships `.rigor.gates.yml` is checked
  # with it (the key off), as the release gate does, and the two engines never run under different configurations.
  describe "the configuration" do
    def tree(dir, name, gates:)
      File.join(dir, name).tap do |path|
        FileUtils.mkdir_p(path)
        File.write(File.join(path, ".rigor.gates.yml"), "parameter_inference: false\n") if gates
      end
    end

    it "is the gates file when every tree has one, and discovery when any lacks it" do
      Dir.mktmpdir do |dir|
        with = tree(dir, "with", gates: true)
        other = tree(dir, "other", gates: true)
        without = tree(dir, "without", gates: false)

        expect(EngineAllocAB.gates_config(with)).to eq(".rigor.gates.yml")
        expect(EngineAllocAB.gates_config(with, other)).to eq(".rigor.gates.yml")
        expect(EngineAllocAB.gates_config(without)).to be_nil
        expect(EngineAllocAB.gates_config(without, with)).to be_nil
        expect(EngineAllocAB.gates_config(with, without)).to be_nil
        expect(EngineAllocAB.gates_config).to be_nil
      end
    end

    def ab(gates:)
      allow(EngineAllocAB).to receive(:materialise) do |_rev, dir, paths = []|
        FileUtils.mkdir_p(dir)
        if gates && paths.empty?
          File.write(File.join(dir, ".rigor.gates.yml"),
                     "parameter_inference: false\neffects: false\n")
        end
      end
      allow(EngineAllocAB).to receive_messages(engine_changed?: true, run_child: run(1_000_000))
      allow(EngineAllocAB).to receive(:report)
      thresholds = File.expand_path("../../bench/thresholds.yml", __dir__)
      EngineAllocAB.run(base: "abc", head: "def", target: "lib", thresholds: thresholds)
    end

    it "is handed to both engines alike" do
      ab(gates: true)
      expect(EngineAllocAB).to have_received(:run_child)
        .with(%r{/base\z}, %r{/corpus\z}, "lib", config: ".rigor.gates.yml")
      expect(EngineAllocAB).to have_received(:run_child)
        .with(%r{/head\z}, %r{/corpus\z}, "lib", config: ".rigor.gates.yml")
      expect(EngineAllocAB).to have_received(:report).with(hash_including(config: ".rigor.gates.yml"), any_args)
    end

    # #409 — a corpus with no configuration at all writes no `effects:` key, so both engines run the generated
    # `effects: false` file rather than discovery: a v0.5.0 engine collects by default and an older one does not.
    it "pins effects off for both engines when the corpus has no gates file" do
      ab(gates: false)
      expect(EngineAllocAB).to have_received(:run_child)
        .with(anything, anything, "lib", config: ".rigor.effects-off.yml").twice
    end

    it "is named in the summary" do
      summary = EngineAllocAB.summary({ base: "a", head: "b", corpus: "a", target: "lib", config: ".rigor.gates.yml" },
                                      run(1), run(1), EngineAllocAB.compare(run(1), run(1), 1.0), 1.0)
      expect(summary).to include("over the corpus at `a` (--config .rigor.gates.yml)")
      summary = EngineAllocAB.summary({ base: "a", head: "b", corpus: "a", target: "lib" },
                                      run(1), run(1), EngineAllocAB.compare(run(1), run(1), 1.0), 1.0)
      expect(summary).to include("(default discovery)")
    end

    it "is unpacked by the child's entry point and handed to measure" do
      allow(EngineAllocAB).to receive(:measure).and_return({})
      expect { EngineAllocAB.child_main(%w[--measure /e /c lib .rigor.gates.yml]) }.to output("{}\n").to_stdout
      expect(EngineAllocAB).to have_received(:measure).with("/e", "/c", "lib", ".rigor.gates.yml")
      expect { EngineAllocAB.child_main(%w[--measure /e /c lib]) }.to output.to_stdout
      expect(EngineAllocAB).to have_received(:measure).with("/e", "/c", "lib", nil)
    end

    # The engine under test is this checkout's, so `measure` loads nothing foreign; the load proof is stubbed anyway.
    it "reaches rigor check inside measure" do
      seen = :unset
      allow(EngineAllocAB).to receive(:run_check) do |_target, out, _err, config:|
        seen = config
        out.write(JSON.generate("diagnostics" => []))
        0
      end
      allow(EngineAllocAB).to receive(:assert_engine_loads)
      Dir.mktmpdir { |dir| EngineAllocAB.measure(EngineAllocAB::ROOT, File.realpath(dir), "lib", ".rigor.gates.yml") }
      expect(seen).to eq(".rigor.gates.yml")
    end

    it "reaches the child's command line" do
      ok = instance_double(Process::Status, success?: true)
      allow(Open3).to receive(:capture2).and_return([JSON.generate(run(1)), ok])
      EngineAllocAB.run_child("/e", "/c", "lib", config: ".rigor.gates.yml")
      expect(Open3).to have_received(:capture2)
        .with({}, RbConfig.ruby, anything, "--measure", "/e", "/c", "lib", ".rigor.gates.yml", chdir: EngineAllocAB::ROOT)
      EngineAllocAB.run_child("/e", "/c", "lib")
      expect(Open3).to have_received(:capture2)
        .with({}, RbConfig.ruby, anything, "--measure", "/e", "/c", "lib", chdir: EngineAllocAB::ROOT)
    end
  end
end
