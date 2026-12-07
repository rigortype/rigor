# frozen_string_literal: true

require "spec_helper"

# ADR-141 WD1 — which inline-RBS reader a project resolves to. Since WD7 the built-in reader is the default, so
# the unstubbed implicit selection prefers it; the table below drives the resolution with each reader made
# available or not. The pre-flip rules stay pinned under a stubbed switch, because setting the switch back is
# how the flip is reverted.
RSpec.describe Rigor::InlineRbsReader do
  def resolve(configured, builtin:, gem:)
    described_class.resolve(configured, builtin: builtin, gem: gem)
  end

  describe ".resolve with the built-in reader not the default (the flip reverted)" do
    before { allow(described_class).to receive(:builtin_default?).and_return(false) }

    it "resolves an unset reader to the gem when it resolves, and to nothing otherwise" do
      expect(resolve(nil, builtin: true, gem: true).reader).to eq(:gem)
      expect(resolve(nil, builtin: true, gem: false).reader).to be_nil
      expect(resolve(nil, builtin: false, gem: true).reader).to eq(:gem)
    end

    it "honours an explicit built-in reader only when it is available" do
      expect(resolve("builtin", builtin: true, gem: true)).to have_attributes(reader: :builtin, error: nil)
      expect(resolve("builtin", builtin: false, gem: true).error).to match(/"builtin".*needs `rbs` 4\.1\.0/)

      allow(described_class).to receive(:builtin_implemented?).and_return(false)
      expect(resolve("builtin", builtin: false, gem: true).error).to match(/"builtin".*not implemented/)
    end

    it "honours an explicit gem reader when it resolves and stands down when it does not" do
      expect(resolve("rbs-inline", builtin: true, gem: true)).to have_attributes(reader: :gem, error: nil)
      expect(resolve("rbs-inline", builtin: true, gem: false)).to have_attributes(reader: nil, error: nil)
    end

    it "rejects a value that names no reader" do
      expect(resolve("steep", builtin: true, gem: true).error).to include('"builtin", "rbs-inline"', '"steep"')
    end
  end

  describe ".resolve with the built-in reader the default (this build)" do
    it "has the switch on" do
      expect(described_class.builtin_default?).to be(true)
    end

    it "prefers the built-in reader, falls back to the gem, and then to nothing" do
      expect(resolve(nil, builtin: true, gem: true).reader).to eq(:builtin)
      expect(resolve(nil, builtin: false, gem: true).reader).to eq(:gem)
      expect(resolve(nil, builtin: false, gem: false).reader).to be_nil
    end

    it "keeps an explicit gem reader even though the built-in one is available" do
      expect(resolve("rbs-inline", builtin: true, gem: true).reader).to eq(:gem)
    end
  end

  describe ".builtin_available?" do
    before { allow(described_class).to receive(:builtin_implemented?).and_return(true) }

    it "needs rbs 4.1.0 or newer, by RubyGems' ordering" do
      expect(described_class.builtin_available?(rbs_version: "4.0.9")).to be(false)
      expect(described_class.builtin_available?(rbs_version: "4.1.0")).to be(true)
      expect(described_class.builtin_available?(rbs_version: "3.10.0")).to be(false)
      expect(described_class.builtin_available?(rbs_version: "4.10.0")).to be(true)
      expect(described_class.builtin_available?(rbs_version: "4.1")).to be(true)
      expect(described_class.builtin_available?(rbs_version: "4.1.0.pre1")).to be(false)
      expect(described_class.builtin_available?(rbs_version: "4.2.0.dev")).to be(true)
    end

    it "is on in this build, so an explicit `reader: builtin` works" do
      RSpec::Mocks.space.proxy_for(described_class).reset

      expect(described_class.builtin_implemented?).to be(true)
    end

    it "is false while the reader is not implemented" do
      allow(described_class).to receive(:builtin_implemented?).and_return(false)

      expect(described_class.builtin_available?(rbs_version: "4.2.0")).to be(false)
    end
  end

  it "answers the auto-wire question from the implicit selection" do
    allow(described_class).to receive_messages(builtin_available?: false, gem_available?: true)
    expect(described_class.reader_available?).to be(true)

    allow(described_class).to receive(:gem_available?).and_return(false)
    expect(described_class.reader_available?).to be(false)
  end

  # ADR-141 WD5 — the population the flip widens: a standalone install on rbs 4.1 or newer, without the gem.
  it "auto-wires where the built-in reader is available even when the gem does not resolve" do
    allow(described_class).to receive_messages(builtin_available?: true, gem_available?: false)

    expect(described_class.reader_available?).to be(true)
  end
end
