# frozen_string_literal: true

require "rigor"
require "rigor/analysis/runner"
require "rigor/analysis/rule_catalog"

# ADR-103 WD15 precondition 5 (#409) — `effect.annotations-unchecked` is retired at v0.5.0. It reported a
# project whose signatures carried `%a{pure}` / `%a{rigor:v1:effect …}` and no `effects:` block; once an
# absent block collects, that project's annotations are checked, and the only way to be off is the
# deliberate `effects: false`. The id stays catalogued so an existing `disable:` entry keeps resolving.
RSpec.describe "effect.annotations-unchecked, retired" do
  def rule
    "effect.annotations-unchecked"
  end

  def envelopes_fixture
    File.expand_path("../../integration/fixtures/effects/envelopes", __dir__)
  end

  def configuration(effects: :absent, **extra)
    data = { "paths" => ["lib"], "signature_paths" => ["sig"] }.merge(extra)
    data["effects"] = effects unless effects == :absent
    Rigor::Configuration.new(data)
  end

  def diagnostics_in(root, configuration)
    Dir.chdir(root) do
      runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
      guarded_run(runner, ["lib"]).diagnostics
    end
  end

  # The project the rule was written for: annotations and no `effects:` key. The key's absence now
  # collects, so the annotations are judged instead of reported as inert.
  it "checks the annotations of a project that writes no effects: key, and reports none as unchecked" do
    found = diagnostics_in(envelopes_fixture, configuration)

    expect(found.map(&:rule)).not_to include(rule)
    expect(found.map(&:rule)).to include("effect.envelope-exceeded")
  end

  it "stays silent under the explicit opt-out, which is a deliberate answer" do
    found = diagnostics_in(envelopes_fixture, configuration(effects: false))

    expect(found.select { |d| d.rule.to_s.start_with?("effect.") }).to be_empty
  end

  it "keeps the id catalogued, so a disable: entry naming it still resolves" do
    expect(Rigor::Analysis::CheckRules::ALL_RULES).to include(rule)
    expect(Rigor::Analysis::RuleCatalog.resolve(rule).size).to eq(1)
    expect(Rigor::Analysis::RuleCatalog.resolve(rule).first.summary).to start_with("Retired in 0.5.0")
  end
end
