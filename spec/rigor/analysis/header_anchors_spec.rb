# frozen_string_literal: true

require "spec_helper"
require "rigor/analysis/header_anchors"

# Issue #3538 (ADR-134 slice F4) — the comparison `IncrementalSession#recheck` makes after a narrowed run. The runs
# themselves are in `header_anchor_incremental_spec.rb`; these pin the arms a run cannot reach.
RSpec.describe Rigor::Analysis::HeaderAnchors do
  def runner_with(anchors) = Struct.new(:header_anchors).new(anchors)

  let(:rows) { { "Wrap::Outer::Leaf" => "Outer::Leaf" } }

  it "holds the anchors a runner folded" do
    expect(described_class.of(runner_with(rows)).rows).to eq(rows)
  end

  it "has not moved when the run folded the same rows" do
    expect(described_class.new(rows).moved?(runner_with(rows.dup), ["a.rb"])).to be(false)
    expect(described_class.new({}).moved?(runner_with({}), ["a.rb"])).to be(false)
  end

  it "has moved when a row appeared, vanished or names another class" do
    held = described_class.new(rows)

    expect(held.moved?(runner_with({}), ["a.rb"])).to be(true)
    expect(described_class.new({}).moved?(runner_with(rows), ["a.rb"])).to be(true)
    expect(held.moved?(runner_with("Wrap::Outer::Leaf" => "Other::Leaf"), ["a.rb"])).to be(true)
  end

  it "has moved when either side is unknown, both included" do
    expect(described_class.new(nil).moved?(runner_with(rows), ["a.rb"])).to be(true)
    expect(described_class.new(rows).moved?(runner_with(nil), ["a.rb"])).to be(true)
    expect(described_class.new(nil).moved?(runner_with(nil), ["a.rb"])).to be(true)
  end

  it "has not moved for a run that served no file, whatever the rows" do
    expect(described_class.new(nil).moved?(runner_with(rows), [])).to be(false)
    expect(described_class.new(rows).moved?(runner_with({}), [])).to be(false)
  end
end
