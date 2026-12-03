# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/slot_landing_sites"

# 3487-G1 (#3571), ADR-116 WD15 — the sites table (spec/fixtures/oracle_rows/slot_landing_sites.yml). Every place in
# the engine that computes where positional values land has a row there and an adapter in
# spec/support/slot_landing_sites.rb, which compares the site with `Inference::SlotLanding`. The slot oracle holds
# that kernel to CRuby, so a row's state is the site's agreement with CRuby (Q7 of the design record).
#
# A `sound` row fails when its site disagrees. A `stale(#N)` row fails when its site stops disagreeing, or when the
# number of shapes it gets wrong moves: the PR that makes the site ask the kernel flips the row.
# `SLOT_ORACLE_REPORT=1` prints the table.
RSpec.describe "the slot landing sites table" do
  # The report is the PR's evidence, printed once after the adapters have run; it reads no example state.
  after(:context) { SlotLandingSites.print_report if ENV["SLOT_ORACLE_REPORT"] } # rubocop:disable RSpec/BeforeAfterAll

  it "has an adapter for every row and a row for every adapter" do
    harness = SlotLandingSites.harness

    expect(harness.fetch("rows").map { |row| row.fetch("id") }).to match_array(SlotLandingSites::ADAPTERS.keys)
    expect(harness.fetch("not_driven")).to all(include("site" => String, "reason" => String))
  end

  SlotLandingSites.harness.fetch("rows").each do |row|
    it "holds #{row.fetch('site')} at #{row.fetch('state')}" do
      shapes, disagreements, unanswered = SlotLandingSites.run(row.fetch("id"))
      stale = row.fetch("parsed_state").kind == :stale
      measured = { "shapes" => shapes, "disagrees" => disagreements.size, "unanswered" => unanswered }
      pinned = { "shapes" => row.fetch("shapes"), "disagrees" => row.fetch("disagrees", 0),
                 "unanswered" => row.fetch("unanswered", 0) }

      expect(measured).to eq(pinned), "first disagreements: #{disagreements.first(3).inspect}"
      expect(disagreements.empty?).to be(!stale)
      expect(row.key?("disagrees") && row.key?("witness")).to be(stale)
    end
  end
end
