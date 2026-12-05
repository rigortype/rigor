# frozen_string_literal: true

require "rigor/references"
require_relative "../../support/must_not_break_corpus"

# Issue #3670 (ADR-136 R0, WD9 gate 1(a)) — the must-not-break corpus the references and rename features are held
# to. The fixtures and their sidecar schema are described in `spec/support/must_not_break_corpus.rb`. Each fixture
# is checked four ways now: its program runs under this Ruby and prints what the sidecar records; the edit an
# incomplete predicate would emit changes what Ruby does (gate 1(a)); `OccurrenceScan` returns the tier-0/1 rows
# the sidecar lists; and the ledger's tier 2 (R3, #3567) answers the rows the sidecar names by `path:line` and, for
# a refusal, at least one of its reasons that R3 computes ({MustNotBreakCorpus.r3_reasons}). Gate 1(b), the predicate
# refusing or emitting an edit Ruby cannot tell apart, is R5b's (#3568).
RSpec.describe "ADR-136 must-not-break corpus" do
  # ADR-136 WD9 "The corpus at R0": the red team's 24 fixtures (21 refuse; A4, A8 and A13 are the exceptions), v1's
  # eight witnesses, the definition red team's closed-set counterexamples with the singleton-extender shape, and
  # `r3b` and `mp` as residuals. The corpus only grows: R3's review (#3697) added `g3` and `g7`.
  it "holds every fixture ADR-136 names for R0, with the disposition it names, and the ones added since" do
    by_source = MustNotBreakCorpus.all.group_by do |fixture|
      fixture.spec.fetch("source")[/\A(rename red team|v1 witness|references review)/]
    end
    tally = by_source.transform_values { |group| group.map { |fixture| fixture.spec.dig("tier2", "rename") }.tally }

    expect(tally).to eq(
      "rename red team" => { "refuse" => 21, "complete_edit" => 1, "annotate" => 1, "known_limit" => 1 },
      "v1 witness" => { "refuse" => 8 },
      "references review" => { "refuse" => 2 },
      nil => { "refuse" => 10, "residual" => 2 }
    )

    rows = by_source.transform_values { |group| group.map { |fixture| fixture.spec.fetch("source").split[-1] } }
    rows["definitions"] = by_source[nil].map { |fixture| fixture.spec.fetch("source")[/(?:team|ADR-136) (\w+)/, 1] }

    expect(rows["rename red team"].tally)
      .to eq(MustNotBreakCorpus::RED_TEAM_ROWS.to_h { |row| [row, row == "A6" ? 5 : 1] })
    expect(rows["v1 witness"]).to match_array(MustNotBreakCorpus::V1_WITNESSES)
    expect(rows["definitions"]).to match_array(MustNotBreakCorpus::DEFINITION_ROWS)
    expect(rows["references review"]).to match_array(MustNotBreakCorpus::REVIEW_ROWS)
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

      named_rows = fixture.spec.dig("tier2", "rows")
      if named_rows
        it "answers the tier-2 row the sidecar names on #{named_rows.keys.join(', ')}" do
          rows = MustNotBreakCorpus.tier2_rows(fixture)
          fixture.spec.dig("tier2", "rows").each do |line, expected|
            expect(rows.fetch(line, []).flat_map { |_shape, verdict, reason| [verdict.to_s, reason] })
              .to include(expected), "#{line}: #{rows[line].inspect}"
          end
        end
      end

      owned = MustNotBreakCorpus.r3_reasons(fixture)
      if fixture.spec.dig("tier2", "rename") == "refuse" && !owned.empty?
        it "refuses with at least one of #{owned.join(', ')} at tier 2" do
          reasons = MustNotBreakCorpus.tier2_rows(fixture).values.flatten(1).filter_map(&:last)
          listed = fixture.spec.dig("tier2", "reasons")

          expect(reasons & listed).not_to be_empty, "tier-2 reasons: #{reasons.uniq.sort.inspect}"
        end
      end

      rename = fixture.spec.fetch("tier2").values_at("rename", "reasons")
      it "answers #{rename.first} #{rename.last.join(', ')} as a rename".rstrip do
        skip "the rename disposition is R5b's (#3568): the full predicate and gate 1(b)"
      end
    end
  end
end
