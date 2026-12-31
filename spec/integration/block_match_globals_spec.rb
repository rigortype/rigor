# frozen_string_literal: true

require "spec_helper"
require_relative "support/fixture_harness"

# Issue #4131 — a block that may run a match only through a `===`, `when` or pin that reads a variable which cannot
# hold a Regexp forgets the match globals as any block that may match does, and marks them, so no report rests on one.
RSpec.describe "fixtures/block_match_globals.rb — match globals past a block judged to run no match" do
  let(:harness) { Rigor::IntegrationSupport::FixtureHarness.new("block_match_globals") }

  it "reads a forgotten `$1` as `String?` whether or not the block is judged" do
    mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
    expect(mismatches.map { |d| [d.line, d.message] }).to be_empty
  end

  it "reports a use of a copy of `$1` only on the marked lines" do
    marked = harness.source.lines.each_with_index.filter_map { |line, i| i + 1 if line.include?("# FORGETS") }
    reported = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }.map(&:line)
    expect(marked).not_to be_empty
    expect(reported).to eq(marked)
  end

  it "reports nothing but those uses and the asserted types" do
    others = harness.errors.reject do |d|
      d.rule == "call.possible-nil-receiver" || d.rule == "dump.type" || d.message.start_with?("assert_type ")
    end
    expect(others.map { |d| [d.line, d.rule] }).to be_empty
  end

  context "with a declared return" do
    let(:harness) { Rigor::IntegrationSupport::FixtureHarness.new("block_match_globals_return") }

    it "reports the return type only on the marked methods" do
      marked = harness.source.lines.each_with_index.filter_map { |line, i| i + 1 if line.include?("# REPORTED") }
      reported = harness.diagnostics.select { |d| d.rule == "def.return-type-mismatch" }.map(&:line)
      expect(marked).not_to be_empty
      expect(reported).to eq(marked)
    end
  end
end
