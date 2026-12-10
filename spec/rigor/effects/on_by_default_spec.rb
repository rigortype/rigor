# frozen_string_literal: true

require "rigor"

# ADR-103 WD15 / WD18 (#409) — effect collection is on by default since v0.5.0, exercised end to end over the
# same tracer fixture `spec/rigor/effects/tracer_collection_spec.rb` uses. This pins two things the
# config-level spec (`spec/rigor/configuration_spec.rb`) cannot: that a configuration with no `effects:` key
# really does make `rigor effects`' report non-empty, and that — because collection is observational
# (ADR-103 WD13) — `rigor check`'s own diagnostics stay byte-identical to a run that writes `effects: false`.
RSpec.describe "effects on by default over the tracer fixture" do
  def fixture
    File.expand_path("../../integration/fixtures/effects/tracer", __dir__)
  end

  # `data` is a raw, non-`DEFAULTS`-merged hash throughout — the same shape `Configuration.new` sees from a
  # loaded `.rigor.yml` with no `effects:` key at all, which is exactly the case the default exists for.
  def configuration(effects: :absent)
    data = { "paths" => [fixture] }
    data["effects"] = effects unless effects == :absent
    Rigor::Configuration.new(data)
  end

  def analyze(configuration)
    runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
    diagnostics = guarded_run(runner, [fixture]).diagnostics
    [runner, diagnostics]
  end

  it "turns effects on and yields a non-empty report with no effects: block written" do
    config = configuration
    runner, = analyze(config)

    expect(config.effects_enabled?).to be(true)
    expect(runner.effect_table).not_to be_empty
    expect(runner.effect_table["Tracer::Reporter#report"].proven.to_a).to eq(%w[io.output.stdout nondeterministic.time])
  end

  it "leaves effects off, and the table empty, under effects: false" do
    config = configuration(effects: false)
    runner, = analyze(config)

    expect(config.effects_enabled?).to be(false)
    expect(runner.effect_table).to be_empty
  end

  # The coexistence gate (ADR-103 WD13): collection is observational, so the default turning collection on
  # cannot move a `rigor check` diagnostic.
  it "produces byte-identical check diagnostics with and without effects: false" do
    off = analyze(configuration(effects: false)).last
    on = analyze(configuration).last

    expect(on.map(&:to_s)).to eq(off.map(&:to_s))
  end
end
