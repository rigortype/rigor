# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/param_overlap"

# ADR-140 WD1 G-R (#3790, slice S1): the oracle held to Ruby values. Each argument type carries sample values; the
# truth of a pair is whether the parameter takes every sample (`:all`), none (`:none`) or some (`:part`), by
# `ReachTruth.takes?` (`is_a?`, `==`, `respond_to?`). Over the whole product a proof must hold; over the pairs the
# oracle can decide from the RBS alone the verdict must equal the truth; the number it cannot decide is pinned.
RSpec.describe "ParamOverlap against Ruby values" do
  let(:loader) { ReachTruth.shared_loader }
  let(:pairs) { ReachTruthMatrix.pairs(loader) }

  it "covers the product it claims" do
    expect(ReachTruthMatrix.arguments.size).to eq(27)
    expect(pairs.size).to eq(ReachTruthMatrix::PARAMS.size * 27)
  end

  it "(a) never proves what a sample refutes" do
    refuted = pairs.reject { |pair| pair[:param] == :ghost }.select do |pair|
      taken = pair[:samples].map { |value| ReachTruth.takes?(pair[:rbs_type], value, loader) }
      (pair[:verdict] == :all && !taken.all?) || (pair[:verdict] == :none && taken.any?)
    end
    expect(refuted.map { |pair| ReachTruthMatrix.describe(pair) }).to eq([])
  end

  it "answers :unknown for a stubbed name whatever the argument" do
    expect(pairs.select { |pair| pair[:param] == :ghost }.map { |pair| pair[:verdict] }.uniq).to eq([:unknown])
  end

  it "(b) answers the truth over every pair the RBS decides" do
    decided = pairs.reject { |pair| ReachTruthMatrix.undecided?(pair, loader) }
    wrong = decided.reject { |pair| pair[:verdict] == pair[:truth] }
    expect(wrong.map { |pair| ReachTruthMatrix.describe(pair) }).to eq([])
  end

  it "(c) leaves a pinned number of pairs undecided" do
    expect(pairs.count { |pair| ReachTruthMatrix.undecided?(pair, loader) }).to eq(ReachTruthMatrix::UNDECIDED)
  end
end
