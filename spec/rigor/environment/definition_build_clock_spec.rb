# frozen_string_literal: true

require "spec_helper"

# Issue #3723 — the seconds a thread spends in first-time RBS definition builds, which a request's typing deadline
# does not count.
RSpec.describe Rigor::Environment::DefinitionBuildClock do
  # A loader stand-in whose builders read the clock once each, as a real build's work would take time.
  let(:host) do
    Class.new do
      prepend Rigor::Environment::DefinitionBuildClock::Measured

      def instance(name) = build_instance_definition(name)

      def singleton(name) = build_singleton_definition(name)

      private

      def build_instance_definition(name) = "#{name}#"

      def build_singleton_definition(name) = "#{name}."
    end
  end

  def with_clock(*readings)
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(*readings)
    before = described_class.seconds
    yield
    described_class.seconds - before
  end

  it "adds a measured block's duration, and a nested block's once" do
    spent = with_clock(10.0, 13.0, 100.0, 200.0) { described_class.measure { described_class.measure { :built } } }

    expect(spent).to eq(3.0)
  end

  it "keeps each thread's total apart" do
    described_class.measure { :built }

    expect(Thread.new { described_class.seconds }.value).to eq(0.0)
  end

  it "measures both of a loader's cache-miss builders, and answers what they built" do
    loader = host.new
    answers = []
    spent = with_clock(1.0, 2.0, 5.0, 9.0) { answers << loader.instance("Item") << loader.singleton("Item") }

    expect([answers, spent]).to eq([["Item#", "Item."], 5.0])
  end

  it "is prepended to RbsLoader, ahead of its builders" do
    ancestors = Rigor::Environment::RbsLoader.ancestors

    expect(ancestors.index(described_class::Measured)).to be < ancestors.index(Rigor::Environment::RbsLoader)
  end
end
