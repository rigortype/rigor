# frozen_string_literal: true

require "rigor/effects/registry"
require "rigor/effects/unknown_label_check"

# ADR-103 WD1 — the sentence `effect.unknown-label` prints, and the precedence inside it.
RSpec.describe Rigor::Effects::UnknownLabelReport do
  let(:registry) do
    Rigor::Effects::Registry.new(
      vocabulary_version: 1, labels: ["io.db", "io.network"],
      retired: { "io.stdout" => %w[io.output.stdout io.output.stderr] }
    )
  end

  it "answers nil where intent is not evident" do
    expect(described_class.for(token: "database", registry: registry)).to be_nil
  end

  it "quotes the nearest recognised spelling" do
    report = described_class.for(token: "io.bd", registry: registry)

    expect(report.message(subject: "Effect envelope on Foo#bar", consequence: "the annotation now bounds nothing"))
      .to eq(
        "Effect envelope on Foo#bar names io.bd, which is not a known effect label (did you mean " \
        "io.db?); the annotation now bounds nothing."
      )
  end

  # A retirement outranks a guess: the registry KNOWS where the label went, so proposing a
  # nearest-neighbour instead would be strictly worse information.
  it "names every replacement for a retired spelling instead of guessing" do
    report = described_class.for(token: "io.stdout", registry: registry)

    expect(report.message(subject: "Effect envelope on Foo#bar", consequence: "it bounds nothing"))
      .to eq(
        "Effect envelope on Foo#bar names io.stdout, which is not a known effect label (io.stdout " \
        "is retired; write one or more of io.output.stdout, io.output.stderr instead); it bounds nothing."
      )
  end

  it "says only that the label is unknown when nothing is close enough to propose" do
    report = described_class.for(token: "widget.render", registry: registry)

    expect(report.message(subject: "Effect envelope on Foo#bar", consequence: "it bounds nothing"))
      .to eq("Effect envelope on Foo#bar names widget.render, which is not a known effect label; it bounds nothing.")
  end

  # ADR-103 WD21 — the shipped vocabulary-2 retirements.
  describe "against the shipped retired table" do
    let(:shipped) { Rigor::Effects::Registry.default }

    def sentence(token)
      described_class.for(token: token, registry: shipped).message(subject: "S", consequence: "c")
    end

    it "says a retirement with no replacement names nothing now" do
      expect(sentence("mutate.local"))
        .to eq("S names mutate.local, which is not a known effect label (mutate.local is retired and names nothing " \
               "now; drop it); c.")
    end

    it "names the retired spelling a label sits under, and its replacement" do
      expect(sentence("io.fs.s3"))
        .to eq("S names io.fs.s3, which is not a known effect label (io.fs is retired; write io.files instead); c.")
    end

    it "offers both global roots for the retired `global`" do
      expect(sentence("global"))
        .to include("(global is retired; write one or more of reads-global, writes-global instead)")
    end
  end
end
