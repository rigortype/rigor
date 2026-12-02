# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"
require "fileutils"
require "tmpdir"
require "yaml"
require_relative "../../tool/coverage_ratchet"

# #3315 and #3556 — `make coverage`'s judge. The scan itself is `rigor coverage --format json` (its call-site fields
# are pinned in spec/rigor/cli/coverage_command_spec.rb); this holds the verdict over a summary: a figure worse than its
# pin past the slack fails, a better one passes with a notice, and a run under another config, without the fields,
# under the floors or past `max_step` cannot pass.
RSpec.describe "tool/coverage_ratchet.rb" do
  let(:pins) do
    {
      "config" => ".rigor.gates.yml",
      "parameter_inference" => false,
      "precision" => { "pin" => 0.6, "slack" => 0.001 },
      "dynamic_call_share" => { "pin" => 0.5, "slack" => 0.001 },
      "shaped_share" => { "pin" => 0.05, "slack" => 0.0002 },
      "floors" => { "expressions" => 350_000, "call_sites" => 90_000 },
      "max_step" => 0.02
    }
  end
  let(:config) { { "path" => ".rigor.gates.yml", "parameter_inference" => false } }

  # 400,000 expressions at 60 % precise and 5 % shaped; 100,000 call sites at 50 % Dynamic, all on their pins.
  def summary(**overrides)
    {
      "expressions_typed" => 400_000, "precise_count" => 240_000, "shaped_count" => 20_000,
      "call_sites" => 100_000, "dynamic_call_count" => 50_000, "parse_errors" => 0
    }.merge(overrides.transform_keys(&:to_s))
  end

  def judge(summary, config: self.config, pins: self.pins)
    ok, lines, = CoverageRatchet.judge(summary: summary, config: config, pins: pins)
    [ok, lines.join("\n")]
  end

  it "passes figures within the slack of their pins, and prints both" do
    ok, text = judge(summary(dynamic_call_count: 50_090, precise_count: 239_700))
    expect(ok).to be(true)
    expect(text).to include("dynamic_call_share: 50.09% (50090 / 100000)", "precision: 59.93%", "ratchet OK")
    expect(text).not_to include("notice")
  end

  it "passes a figure exactly at the edge of its slack, on integer counts that do not divide exactly in binary" do
    # 50,100 / 100,000 - 0.5 is 0.0010000000000000009 in floating point.
    expect(judge(summary(dynamic_call_count: 50_100, precise_count: 239_600)).first).to be(true)
  end

  it "fails a Dynamic call share worse than its pin past the slack, naming the delta command and both ways out" do
    ok, text = judge(summary(dynamic_call_count: 50_200))
    expect(ok).to be(false)
    expect(text).to include(
      "dynamic_call_share is 0.200 points worse than its pin, past the 0.100 points slack by 100 call site(s)",
      "measured against the pin, not against this change's base",
      'git archive "$base" exe lib sig data plugins .rigor.dist.yml .rigor.gates.yml',
      "bundle exec exe/rigor coverage --config .rigor.gates.yml --format json lib > tmp/ratchet-head.json",
      "(1) If the delta is this change's, declare in sig/",
      "(2) Otherwise, or if the loss is deliberate, moving the pin the worse way is a `gate-row` decision",
      "ask the maintainer first",
      "dynamic_call_share.pin: 0.502 # 50200 / 100000"
    )
  end

  it "fails a precision ratio worse than its pin past the slack" do
    expect(judge(summary(precise_count: 239_000)))
      .to match([false, /precision is 0\.250 points worse than its pin, past the 0\.100 points slack by 600 expr/])
  end

  # M-A's shape (#3556): a floor that turns shapes into their nominal erasure leaves `precise_count` where it was.
  it "fails a shaped share worse than its pin past the slack, while precision does not move" do
    ok, text = judge(summary(shaped_count: 19_165))
    expect(ok).to be(false)
    expect(text).to include("precision: 60.0% (240000 / 400000)",
                            "shaped_share is 0.209 points worse than its pin, past the 0.020 points slack by 755 " \
                            "expression(s)",
                            "If the shapes lost went to `refined`, `constant` or `bot`, the types got more precise",
                            "put the `by_tier` deltas in the PR as the evidence",
                            "If they went to `nominal` or a Dynamic tier, the change erased shapes",
                            "If the erasure is deliberate, moving the pin the worse way is a `gate-row` decision",
                            "shaped_share.pin: 0.0479 # 19165 / 400000")
    expect(text).not_to match(/precision is .* worse/)
    expect(text).not_to include("declare in sig/")
  end

  it "passes a shaped share worse than its pin within the slack" do
    expect(judge(summary(shaped_count: 19_920))).to match([true, %r{shaped_share: 4\.98% \(19920 / 400000\)}])
  end

  it "passes a figure better than its pin past the slack, with a notice that prints the tighter pin line" do
    ok, text = judge(summary(dynamic_call_count: 49_800, precise_count: 241_000))
    expect(ok).to be(true)
    expect(text).to include(
      "notice: dynamic_call_share is 0.200 points better than its pin",
      "dynamic_call_share.pin: 0.498 # 49800 / 100000",
      "notice: precision is 0.250 points better than its pin",
      "precision.pin: 0.6025 # 241000 / 400000",
      "ratchet OK"
    )
  end

  it "rounds a new pin toward the worse side" do
    # 0.498015 and 0.602575: rounding to the nearest would give 0.4980 and 0.6026, each claiming more than measured.
    _, text = judge(summary(call_sites: 200_000, dynamic_call_count: 99_603, expressions_typed: 400_000,
                            precise_count: 241_030))
    expect(text).to include("dynamic_call_share.pin: 0.4981 #", "precision.pin: 0.6025 #")
  end

  it "fails a move past max_step in either direction as an instrument change" do
    expect(judge(summary(dynamic_call_count: 0)))
      .to match([false, /dynamic_call_share moved 50\.000 points from its pin, more than max_step.*Fix the instrument/])
    expect(judge(summary(dynamic_call_count: 53_000))).to match([false, /moved 3\.000 points from its pin/])
  end

  it "fails a scan under either floor" do
    expect(judge(summary(call_sites: 89_999, dynamic_call_count: 45_000)))
      .to match([false, /counted 89999 call sites, under the floor of 90000/])
    expect(judge(summary(expressions_typed: 349_999, precise_count: 210_000)))
      .to match([false, /counted 349999 expressions, under the floor of 350000/])
  end

  it "fails a summary without the shaped count" do
    expect(judge(summary.except("shaped_count"))).to match([false, /lacks shaped_count/])
  end

  describe ".reading" do
    it "lifts the shaped tier's count from by_tier into the summary" do
      document = { "summary" => { "expressions_typed" => 10 }, "by_tier" => { "shaped" => { "count" => 3 } } }
      expect(CoverageRatchet.reading(document)).to eq("expressions_typed" => 10, "shaped_count" => 3)
    end

    it "leaves the count out when the document has no shaped tier, so the judge refuses it" do
      expect(CoverageRatchet.reading({ "summary" => { "expressions_typed" => 10 } }))
        .to eq("expressions_typed" => 10)
    end
  end

  it "fails a summary without the call-site fields" do
    ok, text = judge(summary.except("call_sites", "dynamic_call_count"))
    expect(ok).to be(false)
    expect(text).to include("lacks call_sites, dynamic_call_count")
  end

  it "fails a parse error" do
    expect(judge(summary(parse_errors: 1))).to match([false, /1 file\(s\) did not parse/])
  end

  it "fails a run under another config, or with parameter_inference other than pinned" do
    expect(judge(summary, config: { "path" => ".rigor.dist.yml", "parameter_inference" => false }))
      .to match([false, /ran under ".rigor.dist.yml".*pass `--config .rigor.gates.yml`/])
    expect(judge(summary, config: { "path" => ".rigor.gates.yml", "parameter_inference" => true }))
      .to match([false, /parameter_inference is true/])
  end

  it "is configured with every key the judge reads, under the self-check's gates config" do
    committed = YAML.safe_load_file(CoverageRatchet::PINS)
    expect(committed).to include("config" => ".rigor.gates.yml", "parameter_inference" => false)
    expect(committed.dig("precision", "pin")).to be_between(0.5, 0.7)
    expect(committed.dig("dynamic_call_share", "pin")).to be_between(0.3, 0.6)
    expect(committed.dig("shaped_share", "pin")).to be_between(0.03, 0.08)
    expect(committed.keys).to include("floors", "max_step")
  end

  # `run` itself, with the scan stubbed: the exit status, the refusal before the scan, and `--tighten`.
  describe "run" do
    let(:gates_config) { File.join(CoverageRatchet::ROOT, ".rigor.gates.yml") }
    let(:scan_summary) { summary }
    let(:scan_status) { 0 }
    let(:dir) { Dir.mktmpdir }

    after { FileUtils.rm_rf(dir) }

    before do
      File.write(pins_path, File.read(CoverageRatchet::PINS)
        .sub(/^(precision:\n  pin: )\S+.*$/, '\10.6 # x').sub(/^(dynamic_call_share:\n  pin: )\S+.*$/, '\10.5 # y')
        .sub(/^(shaped_share:\n  pin: )\S+.*$/, '\10.05 # z'))
      allow(Rigor::CLI).to receive(:start) do |_argv, out:|
        # The shaped count reaches the judge from `by_tier`, as `rigor coverage --format json` prints it.
        shaped = { "shaped" => { "count" => scan_summary.fetch("shaped_count") } }
        out.write(JSON.generate({ "summary" => scan_summary.except("shaped_count"), "by_tier" => shaped }))
        scan_status
      end
    end

    def pins_path = File.join(dir, "pins.yml")

    def run_ratchet(*argv)
      out = StringIO.new
      status = CoverageRatchet.run(["--pins", pins_path, *argv], out: out)
      [status, out.string]
    end

    it "exits 0 on a passing scan, after running the scan under the given config" do
      status, out = run_ratchet("--config", gates_config, "lib")
      expect(status).to eq(0)
      expect(out).to include("ratchet OK")
      expect(Rigor::CLI).to have_received(:start)
        .with(["coverage", "--config", gates_config, "--format", "json", "lib"], out: anything)
    end

    context "when the scan is worse than a pin" do
      let(:scan_summary) { summary(dynamic_call_count: 50_200) }

      it "exits 1" do
        expect(run_ratchet("--config", gates_config, "lib")).to match([1, /worse than its pin/])
      end
    end

    context "when the scan's shaped tier is worse than its pin" do
      let(:scan_summary) { summary(shaped_count: 19_165) }

      it "exits 1" do
        expect(run_ratchet("--config", gates_config, "lib")).to match([1, /shaped_share is 0\.209 points worse/])
      end
    end

    context "when the scan itself exits non-zero" do
      let(:scan_status) { 1 }

      it "exits 1 even though the figures pass" do
        expect(run_ratchet("--config", gates_config, "lib").first).to eq(1)
      end
    end

    it "refuses a config at another path, even with the key off, before scanning" do
      other = File.join(dir, "other.yml")
      File.write(other, "parameter_inference: false\n")
      status, out = run_ratchet("--config", other, "lib")
      expect(status).to eq(1)
      expect(out).to include("but the pins are measured under .rigor.gates.yml")
      expect(Rigor::CLI).not_to have_received(:start)
    end

    context "when the scan is better than both pins" do
      let(:scan_summary) { summary(dynamic_call_count: 49_800, precise_count: 241_000) }

      it "exits 0 with the notice and leaves the pins alone without --tighten" do
        before = File.read(pins_path)
        expect(run_ratchet("--config", gates_config, "lib")).to match([0, /notice: dynamic_call_share/])
        expect(File.read(pins_path)).to eq(before)
      end

      it "writes both gains into the pins file with --tighten, and nothing else" do
        before = File.read(pins_path)
        expect(run_ratchet("--config", gates_config, "--tighten", "lib")).to match([0, /tightened precision, dyn/])
        after = File.read(pins_path)
        expect(after).to include("precision:\n  pin: 0.6025 # 241000 / 400000\n",
                                 "dynamic_call_share:\n  pin: 0.498 # 49800 / 100000\n")
        expect(after.lines - before.lines).to eq(["  pin: 0.6025 # 241000 / 400000\n",
                                                  "  pin: 0.498 # 49800 / 100000\n"])
      end
    end

    context "when the scan's shaped share is better than its pin" do
      # #3556 review: the tighten pattern finds the `shaped_share:` block's pin line like the other two.
      let(:scan_summary) do
        summary(expressions_typed: 414_143, precise_count: 248_486, shaped_count: 22_463)
      end

      it "rewrites the shaped_share pin line with --tighten" do
        expect(run_ratchet("--config", gates_config, "--tighten", "lib")).to match([0, /tightened .*shaped_share/])
        expect(File.read(pins_path)).to include("shaped_share:\n  pin: 0.0542 # 22463 / 414143\n")
      end
    end

    context "when the scan is worse than a pin but within the slack" do
      let(:scan_summary) { summary(precise_count: 239_800, dynamic_call_count: 50_050) }

      it "passes and leaves both pins alone with --tighten" do
        before = File.read(pins_path)
        expect(run_ratchet("--config", gates_config, "--tighten", "lib").first).to eq(0)
        expect(File.read(pins_path)).to eq(before)
      end
    end

    context "when the scan is worse than one pin past the slack and better than the other" do
      let(:scan_summary) { summary(precise_count: 239_000, dynamic_call_count: 49_800) }

      it "fails and writes neither pin with --tighten" do
        before = File.read(pins_path)
        expect(run_ratchet("--config", gates_config, "--tighten", "lib").first).to eq(1)
        expect(File.read(pins_path)).to eq(before)
      end
    end
  end
end
