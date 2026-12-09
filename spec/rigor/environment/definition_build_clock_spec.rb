# frozen_string_literal: true

require "spec_helper"

# Issue #3723 — the seconds a loader spends in first-time RBS definition builds, which a request's typing deadline does
# not count.
RSpec.describe Rigor::Environment::DefinitionBuildClock do
  # A loader stand-in: its `@state` and its two cache-miss builders. The singleton builder of `Sub` nests an instance
  # build, as a real singleton build walks the instance side first.
  let(:host) do
    Class.new do
      prepend Rigor::Environment::DefinitionBuildClock

      def initialize = (@state = {})

      def instance(name) = build_instance_definition(name)

      def singleton(name) = build_singleton_definition(name)

      private

      def build_instance_definition(name) = "#{name}#"

      def build_singleton_definition(name) = name == "Sub" ? "#{build_instance_definition(name)}." : "#{name}."
    end
  end

  def with_clock(*readings)
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(*readings)
    yield
  end

  it "adds each outermost build's duration, and answers what the builders built" do
    loader = host.new
    answers = with_clock(1.0, 2.0, 5.0, 9.0) { [loader.instance("Item"), loader.singleton("Item")] }

    expect([answers, loader.definition_build_seconds]).to eq([["Item#", "Item."], 5.0])
  end

  it "counts a build nested in another once" do
    loader = host.new
    with_clock(10.0, 13.0, 100.0, 200.0) { loader.singleton("Sub") }

    expect(loader.definition_build_seconds).to eq(3.0)
  end

  it "is prepended to RbsLoader, ahead of its builders" do
    ancestors = Rigor::Environment::RbsLoader.ancestors

    expect(ancestors.index(described_class)).to be < ancestors.index(Rigor::Environment::RbsLoader)
  end
end
