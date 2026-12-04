# frozen_string_literal: true

require "rigor/references"
require_relative "../../support/must_not_break_corpus"

# Issue #3670 (ADR-136 R0, WD9 gate 1(a)) — the must-not-break corpus the references and rename features are held
# to. The fixtures and their sidecar schema are described in `spec/support/must_not_break_corpus.rb`. Each fixture
# is checked three ways now: its program runs under this Ruby and prints what the sidecar records; the edit an
# incomplete predicate would emit changes what Ruby does (gate 1(a)); and `OccurrenceScan` returns the tier-0/1 rows
# the sidecar lists. What tier 2 must answer is recorded and left pending until R3 (#3567) computes the verdicts;
# gate 1(b), the predicate refusing or emitting an edit Ruby cannot tell apart, is R5b's (#3568).
RSpec.describe "ADR-136 must-not-break corpus" do
  # ADR-136 WD9 "The corpus at R0": the red team's 24 fixtures (21 refuse; A4, A8 and A13 are the exceptions), v1's
  # eight witnesses, the definition red team's closed-set counterexamples with the singleton-extender shape, and
  # `r3b` and `mp` as residuals. The corpus only grows.
  it "holds every fixture ADR-136 names for R0, with the disposition it names" do
    by_source = MustNotBreakCorpus.all.group_by do |fixture|
      fixture.spec.fetch("source")[/\A(rename red team|v1 witness)/]
    end
    tally = by_source.transform_values { |group| group.map { |fixture| fixture.spec.dig("tier2", "rename") }.tally }

    expect(tally).to eq(
      "rename red team" => { "refuse" => 21, "complete_edit" => 1, "annotate" => 1, "known_limit" => 1 },
      "v1 witness" => { "refuse" => 8 },
      nil => { "refuse" => 10, "residual" => 2 }
    )

    rows = by_source.transform_values { |group| group.map { |fixture| fixture.spec.fetch("source").split[-1] } }
    rows["definitions"] = by_source[nil].map { |fixture| fixture.spec.fetch("source")[/(?:team|ADR-136) (\w+)/, 1] }

    expect(rows["rename red team"].tally)
      .to eq(MustNotBreakCorpus::RED_TEAM_ROWS.to_h { |row| [row, row == "A6" ? 5 : 1] })
    expect(rows["v1 witness"]).to match_array(MustNotBreakCorpus::V1_WITNESSES)
    expect(rows["definitions"]).to match_array(MustNotBreakCorpus::DEFINITION_ROWS)
  end

  MustNotBreakCorpus.all.each do |fixture|
    describe "#{fixture.id} (#{fixture.spec.fetch('source')})" do
      it "runs under this Ruby and prints what the sidecar records" do
        expect(MustNotBreakCorpus.outcome(fixture)).to eq([fixture.spec.fetch("stdout"), true])
      end

      it "breaks under the edit an incomplete predicate emits (gate 1(a))" do
        expect(MustNotBreakCorpus.outcome(fixture, edit: fixture.spec.fetch("edit")))
          .not_to eq(MustNotBreakCorpus.outcome(fixture))
      end

      it "has the tier-0/1 rows the sidecar lists, one per match" do
        result = Rigor::References::OccurrenceScan.new(fixture.dir).scan(fixture.spec.fetch("name"))

        expect(MustNotBreakCorpus.tier1_rows(result, fixture.dir))
          .to eq(MustNotBreakCorpus.sorted(fixture.spec.fetch("tier1")))
        expect([result.spelled_rows.size, result.unreadable, result.binary]).to eq([result.match_count, [], []])
      end

      tier2 = fixture.spec.fetch("tier2")
      it "answers #{tier2.fetch('rename')} #{tier2.fetch('reasons').join(', ')} at tier 2".rstrip do
        skip "tier 2 is R3's (#3567): the family, reverse ancestry and WD3's verdicts; the refusal is R5b's (#3568)"
      end
    end
  end
end
