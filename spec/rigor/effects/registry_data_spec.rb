# frozen_string_literal: true

require "spec_helper"

# Pins the shipped vocabulary in `data/effects/registry.yml`. The file is hand-written, not
# generated, and every row is a vocabulary decision recorded in ADR-103 WD2 / WD14 / WD21 and normative in
# `docs/type-specification/effect-labels.md` — so a change to it must be a deliberate edit here too.
RSpec.describe "the shipped effect-label registry" do
  subject(:registry) { Rigor::Effects::Registry.default }

  # PHPStan 2.4's names (`PHPStan\Reflection\SideEffects`), shared with Steins (its ADR-0107; ADR-103 WD21).
  let(:phpstan_names) do
    %w[
      exit io io.db io.files io.network io.output io.process nondeterministic nondeterministic.random
      nondeterministic.time reads-global sleep writes-args writes-global writes-global.headers writes-this
    ]
  end

  # Children finer than upstream's names, kept under them (Steins ADR-0107 § 5), and WD20's memo write.
  let(:finer_children) do
    %w[
      io.files.read io.files.write io.input io.network.http io.output.buffer io.output.stdout io.output.stderr
      io.process.ipc io.process.signal writes-this.memo
    ]
  end

  # Proposed shared core leaves, to raise with Steins.
  let(:proposed_shared) { %w[io.db.read io.db.write io.db.transaction] }

  # Extension roots upstream has no label for. `failure.*` is Steins' own family (its ADR-0042),
  # registered here and never produced: it names why a failure arm exists rather than what a method
  # does, and exists so a Steins-authored policy parses (WD16).
  let(:extensions) { %w[ffi failure failure.environment failure.input failure.resource] }

  # Named global-state cells (ADR-103 WD22): Steins' `env`, `timezone`, `encoding` and `locale`,
  # PHPStan's `session`, and Rigor's `cwd`, each under both global roots.
  let(:global_cells) do
    %w[cwd encoding env locale session timezone].flat_map { |cell| ["reads-global.#{cell}", "writes-global.#{cell}"] }
  end

  # The small set of application-meaning roots a policy actually names. Rigor-owned and proposed to
  # Steins, which holds ecosystem labels outside its builtin set (ADR-103 WD16).
  let(:application_meaning) { %w[telemetry email.send job.enqueue cache.read cache.write] }

  it "carries vocabulary version 2" do
    expect(registry.vocabulary_version).to eq(2)
  end

  it "declares exactly the six groups and nothing else" do
    expected = (phpstan_names + finer_children + global_cells + proposed_shared + extensions +
                application_meaning).sort

    expect(registry.labels).to eq(expected)
  end

  it "carries PHPStan 2.4's names" do
    expect(registry.labels).to include(*phpstan_names)
  end

  it "declares every label in the grammar" do
    registry.labels.each do |label|
      expect(Rigor::Effects::Label.valid?(label)).to be(true), "#{label.inspect} is not a well-formed label"
    end
  end

  # WD21 — every vocabulary-1 spelling that moved names where it went; none of them is still a label.
  it "retires every vocabulary-1 spelling that moved, and no current label" do
    registry.labels.each { |label| expect(registry.retired(label)).to be_nil }
    expect(registry.retired("mutate.self")).to eq(["writes-this"])
    expect(registry.retired("nondet.time")).to eq(["nondeterministic.time"])
    expect(registry.retired("io.signal")).to eq(["io.process.signal"])
    expect(registry.retired("global")).to eq(%w[reads-global writes-global])
    expect(registry.retired("mutate.local")).to eq([])
    expect(registry.retired("io.sql")).to be_nil
  end

  it "opens only the roots the layers name" do
    expect(registry.roots).to eq(
      %w[cache email exit failure ffi io job nondeterministic reads-global sleep telemetry writes-args writes-global
         writes-this]
    )
  end

  it "recognises the interior nodes a bound may name" do
    %w[io io.db io.files io.network io.output io.process nondeterministic email job cache].each do |label|
      expect(registry.known?(label)).to be(true), "expected #{label.inspect} to be a recognised bound"
    end
  end

  # A label under a retired spelling in `effects.labels:` is left out alone: it must not un-name the
  # project's other labels or a plugin's (review of #3896).
  it "leaves a project label under a retired spelling out of the vocabulary, and keeps the rest" do
    configuration = instance_double(Rigor::Configuration, effects_labels: %w[billing.charge mutate.cache])
    extended = Rigor::Effects::Registry.for_configuration(configuration)

    expect(extended.known?("billing.charge")).to be(true)
    expect(extended.known?("mutate.cache")).to be(false)
    expect(extended.retirement_of("mutate.cache")).to eq(["mutate", %w[writes-this writes-args writes-global]])
  end

  it "keeps a retired root reserved" do
    expect { registry.with(labels: ["mutate.foo"], owner: nil) }
      .to raise_error(Rigor::Effects::Registry::OwnershipError, /"mutate" is a retired/)
    expect { registry.with(labels: ["io.fs.s3"], owner: nil) }
      .to raise_error(Rigor::Effects::Registry::OwnershipError, /write under io\.files instead/)
  end

  it "does not recognise a plausible label nobody registered" do
    expect(registry.known?("io.smtp")).to be(false)
    expect(registry.known?("rails.activejob.enqueue")).to be(false)
  end

  it "suggests a registered spelling for a near miss" do
    expect(registry.suggest("nondeterministic.tim")).to eq("nondeterministic.time")
    expect(registry.suggest("io.files.writ")).to eq("io.files.write")
  end

  it "is packaged with the gem" do
    # `Registry.default` degrades to an empty vocabulary when the data file is missing, so an
    # omission from the gemspec's file list would be silent at runtime.
    root = File.expand_path("../../..", __dir__)
    spec = Gem::Specification.load(File.join(root, "rigortype.gemspec"))

    expect(spec.files).to include("data/effects/registry.yml")
  end
end
