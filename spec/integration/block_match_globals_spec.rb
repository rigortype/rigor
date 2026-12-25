# frozen_string_literal: true

require "spec_helper"
require_relative "support/fixture_harness"

# Issue #4131 — a block that may run a match only through a `===`, `when` or pin that reads a variable which cannot
# hold a Regexp leaves the match globals `Dynamic[top]` instead of `String?`.
RSpec.describe "fixtures/block_match_globals.rb — match globals past a block judged to run no match" do
  let(:harness) { Rigor::IntegrationSupport::FixtureHarness.new("block_match_globals") }

  it "reads `$1` as `Dynamic[top]` where every match in the block is judged, and forgets it elsewhere" do
    mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
    expect(mismatches.map { |d| [d.line, d.message] }).to be_empty
  end

  it "reports a copy of `$1` only on the marked lines" do
    marked = harness.source.lines.each_with_index.filter_map { |line, i| i + 1 if line.include?("# FORGETS") }
    reported = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }.map(&:line)
    expect(marked).not_to be_empty
    expect(reported).to eq(marked)
  end
end
