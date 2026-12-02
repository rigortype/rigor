# frozen_string_literal: true

# ADR-133 WD4: an ADR's status block is its decision and its pointers, and the README cell is generated from
# it. Every ADR is held to that shape here. The legacy list that exempted unconverted ADRs during the migration
# emptied on 2026-12-02 (#3505) and must stay empty: an ADR put back on it would escape every check below.

require "spec_helper"
require_relative "../../tool/adr_status"

RSpec.describe "ADR status shape (ADR-133)" do
  let(:all) { AdrStatus.corpus }
  let(:legacy) { AdrStatus.legacy_numbers }
  let(:converted) { all.values.reject { |adr| legacy.include?(adr.number) } }

  describe "the legacy list" do
    it "names only ADRs that exist" do
      expect(legacy - all.keys).to be_empty
    end

    it "lists each ADR once" do
      expect(legacy.tally.select { |_, count| count > 1 }.keys).to be_empty
    end

    it "is empty: every ADR is in ADR-133's shape (#3505)" do
      expect(legacy).to be_empty
    end

    it "drops an ADR once it is converted" do
      expect(legacy.select { |n| AdrStatus.converted?(all.fetch(n)) }).to be_empty
    end
  end

  describe "a converted ADR" do
    it "has a status block of only Status, Tracked in and Grounding (WD4 item 1)" do
      errors = converted.flat_map { |adr| AdrStatus.shape_errors(adr).map { |e| "ADR-#{adr.number}: #{e}" } }
      expect(errors).to be_empty
    end

    it "has the README cell its status block generates (WD4 item 2)" do
      cells = AdrStatus.readme_cells
      mismatches = converted.filter_map do |adr|
        expected = AdrStatus.render_cell(adr, all)
        "ADR-#{adr.number}: README says #{cells[adr.number].inspect}, expected #{expected.inspect}" \
          unless cells[adr.number] == expected
      end
      expect(mismatches).to be_empty, "run `ruby tool/adr_status.rb index`:\n#{mismatches.join("\n")}"
    end

    it "keeps the generated cell within ADR-97's 200 characters" do
      expect(converted.map { |adr| AdrStatus.render_cell(adr, all) }.select { |c| c.size > 200 }).to be_empty
    end

    it "names an ADR or a document in every partial-supersession mark (WD4 items 2 and 3)" do
      unreadable = converted.flat_map { |adr| AdrStatus.unreadable_marks(adr).map { |t| "ADR-#{adr.number}: #{t}" } }
      expect(unreadable).to be_empty
    end

    it "states no issue's state outside a dated section (WD4 item 4)" do
      hits = converted.flat_map { |adr| AdrStatus.lint_hits(adr).map { |s| "ADR-#{adr.number}: #{s}" } }
      expect(hits).to be_empty
    end
  end

  it "marks every partial supersession with a converted side on both sides (WD4 item 3)" do
    expect(AdrStatus.symmetry_errors(all, legacy)).to be_empty
  end

  it "lists only Accepted ADRs as AGENTS.md premises, once converted (WD4 item 5)" do
    expect(AdrStatus.premise_errors(all, legacy)).to be_empty
  end
end
