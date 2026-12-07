# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"

require "rigor/cli"
require "rigor/cli/sig_gen_command"

# ADR-103 WD9 (#391) — the CLI half of sig-gen's annotation emission: the opt-in gate, the
# `--effect-envelopes` flag, the JSON field, and the stderr line that says what was withheld.
RSpec.describe Rigor::CLI::SigGenCommand do
  let(:fixture) { File.expand_path("../../integration/fixtures/sig_gen/effect_annotations", __dir__) }

  let(:root) do
    Dir.mktmpdir.tap { |dir| FileUtils.cp_r(File.join(fixture, "."), dir) }
  end

  around { |example| Dir.chdir(root) { example.run } }

  after { FileUtils.remove_entry(root) }

  def config_file(effects:, inline: false)
    body = +"paths:\n  - lib\nsignature_paths:\n  - sig\n"
    # The fixture's own-line `# @rbs %a{…}` is the `rbs-inline` gem's grammar, which the default built-in reader drops
    # (ADR-141), so the gem reader is named.
    if inline
      body << <<~YAML
        plugins:
          - gem: rigor-rbs-inline
            id: rbs-inline
            config:
              require_magic_comment: false
              reader: rbs-inline
      YAML
    end
    body << "effects:\n  tolerated:\n    - telemetry\n" if effects
    path = File.join(root, ".rigor.yml")
    File.write(path, body)
    path
  end

  def run(*argv, effects: true, inline: false)
    out = StringIO.new
    err = StringIO.new
    config = config_file(effects: effects, inline: inline)
    status = described_class.new(argv: argv + ["--config=#{config}"], out: out, err: err).run
    [status, out.string, err.string]
  end

  it "prints %a{pure} above the declaration it binds when the effects opt-in is on" do
    _status, out, = run("--print")

    expect(out).to match(/%a\{pure\}\n\s*def label:/)
    expect(out).not_to include("%a{rigor:v1:effect")
  end

  it "adds the labelled envelope only under --effect-envelopes" do
    _status, out, = run("--print", "--effect-envelopes")

    expect(out).to include("%a{rigor:v1:effect io.output.stdout}")
  end

  it "carries the emission in named JSON fields" do
    _status, out, = run("--print", "--format=json")
    rows = JSON.parse(out).fetch("candidates").to_h { |row| [row["method"], row] }

    expect(rows.fetch("label").fetch("effect_annotations")).to eq(["%a{pure}"])
    expect(rows.fetch("label").fetch("effect_reason")).to eq("sig.effect.emitted")
    expect(rows.fetch("note").fetch("effect_reason")).to eq("sig.effect.withheld-tolerated")
    expect(rows.fetch("dispatch").fetch("effect_reason")).to eq("sig.effect.withheld-non-exhaustive")
    expect(rows.fetch("via_envelope").fetch("effect_reason")).to eq("sig.effect.withheld-declared")
    expect(rows.fetch("via_gem").fetch("effect_reason")).to eq("sig.effect.withheld-unclaimed-callee")
    expect(rows.fetch("u").fetch("effect_reason")).to eq("sig.effect.withheld-unclaimed-callee")
    expect(rows.fetch("store").fetch("effect_reason")).to eq("sig.effect.withheld-declared")
    expect(rows.fetch("typoed").fetch("effect_reason")).to eq("sig.effect.withheld-declared")
  end

  it "names the withheld reasons once on stderr in text mode" do
    _status, _out, err = run("--print")

    expect(err).to include("sig.effect.withheld-tolerated: 1")
    expect(err).to include("sig.effect.withheld-non-exhaustive: 1")
    expect(err).to include("sig.effect.withheld-declared: 3")
    expect(err).to include("sig.effect.withheld-unclaimed-callee: 3")
  end

  # ADR-45's whole-run cache serves the propagated table without analysing a file, so nothing on the
  # per-file path runs on the second invocation — including the one that used to be the only builder of
  # the envelope index. A gate that exists only on a cold run is a gate that does not exist: the same
  # command would withhold the first time a user ran it and emit the second. This is the class of defect
  # `project_warm_run_fast_path_skips_appended_diagnostics` records, so the emission is judged both ways.
  describe "on a warm whole-run cache hit" do
    def reasons(*argv, **)
      _status, out, = run(*argv, "--format=json", **)
      JSON.parse(out).fetch("candidates").to_h { |row| [row["method"], row["effect_reason"]] }
    end

    it "still withholds from a method whose sig/ declaration states a bound" do
      cold = reasons("--print")
      warm = reasons("--print")
      third = reasons("--print")

      expect(cold.fetch("store")).to eq("sig.effect.withheld-declared")
      expect(warm.fetch("store")).to eq("sig.effect.withheld-declared")
      expect(third.fetch("store")).to eq("sig.effect.withheld-declared")
    end

    # The rbs-inline half is the one a warm miss would actually WRITE: the annotation lives in the `.rb`
    # file, so the writer's `.rbs` target carries none and the left-unreadable rule does not catch it.
    it "still withholds from the rbs-inline spelling" do
      require "rigor-rbs-inline"
      Rigor::Plugin.register(Rigor::Plugin::RbsInline) unless Rigor::Plugin.registered_for("rbs-inline")

      cold = reasons("--print", inline: true)
      warm = reasons("--print", inline: true)

      expect(cold.fetch("persist")).to eq("sig.effect.withheld-declared")
      expect(warm.fetch("persist")).to eq("sig.effect.withheld-declared")
    end
  end

  # The cache is `rigor check`'s, reached through the same factory, so the flag that turns it off is
  # `rigor check`'s too — and a flag that claims to write nothing has to be held to it.
  it "writes no cache under --no-cache" do
    run("--print", "--no-cache")

    expect(Dir.exist?(File.join(root, ".rigor"))).to be(false)
  end

  it "writes one when the flag is absent" do
    run("--print")

    expect(Dir.exist?(File.join(root, ".rigor"))).to be(true)
  end

  # The acceptance criteria's control: a project that writes no `effects:` block sees nothing. Since v0.5.0
  # (#409) such a project collects by default, but sig-gen's opt-in is the written block (#3666).
  describe "with no written effects: block" do
    it "prints exactly what it printed before the annotation slot was filled" do
      _status, off, = run("--print", effects: false)
      _status, on, = run("--print")

      expect(off).not_to include("%a{")
      expect(off).to eq(on.gsub(/^ *%a\{pure\}\n/, ""))
    end

    it "carries no effect fields in the JSON payload" do
      _status, out, = run("--print", "--format=json", effects: false)

      expect(out).not_to include("effect_annotations")
      expect(out).not_to include("effect_reason")
    end

    # #3666 — until 135-S7, effects that are on only because the default filled the absent key emit nothing;
    # the written block (every example above) is what opts sig-gen in.
    it "emits nothing when effects are on only by default" do
      _status, default_on, = run("--print", effects: false)
      expect(Rigor::Configuration.load(File.join(root, ".rigor.yml")).effects_enabled?).to be(true)
      _status, written, = run("--print")

      expect(default_on).not_to include("%a{")
      expect(written).to match(/%a\{pure\}\n\s*def label:/)
    end

    # A flag that silently does nothing is worse than one that is refused; this one is neither.
    it "says so when --effect-envelopes is passed anyway" do
      _status, out, err = run("--print", "--effect-envelopes", effects: false)

      expect(err).to include("--effect-envelopes needs the `effects:` opt-in")
      expect(out).not_to include("%a{")
    end
  end
end
