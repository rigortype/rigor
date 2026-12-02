# frozen_string_literal: true

require "spec_helper"
require_relative "../support/mut_soundness_matrix"

# 135-M0 (#3555), ADR-135's I4, I5 and I7 harness, pinned at today's answers. Every row of
# spec/fixtures/oracle_rows/mut_soundness_matrix.yml is a correct Ruby program about a local content fact (a tuple, a
# hash shape, a literal String or Set, an emptiness witness, a narrowed element), run under CRuby and under the engine
# (spec/support/mut_soundness_matrix.rb). The cell is computed, then compared with the pinned state (the H-F0
# convention, spec/support/oracle_rows.rb):
#
# - `stale(#N)`: the engine reports on the program (any non-info diagnostic outside the sentinel), or a `dump_type`
#   answers a type that rejects the value Ruby printed. A stale row really disagrees: Ruby ran every reported line,
#   and took the arm a reported always-truthy/always-falsey condition says it never takes.
# - `withheld(rule)`: silent, and some `dump_type` admits Ruby's value only through a gradual part (`Dynamic[...]`,
#   `untyped`, a bare `Array` or `Hash`), the mark today's floors leave: a named rule gave up the precise fact.
# - `sound`: silent, and every `dump_type` admits Ruby's value without a gradual part.
#
# Admission is read off the printed type without the engine (spec/support/described_type_admission.rb); a dump either
# side of which it cannot read fails the row, so no cell rests on an unread answer. A `dump_type` is the last use of
# the local it reads (#3457: a probe widens what it probes for later reads).
RSpec.describe "the runtime soundness matrix for local content facts (135-M0)", type: :runner do
  include MutSoundnessMatrix

  let(:rows) { MutSoundnessMatrix.rows }

  MutSoundnessMatrix.rows.each do |row|
    it "#{row['id']} is #{row['parsed_state']}" do
      w = witness(row)
      expect(w[:ok]).to be(true), "Ruby did not run the program to its end:\n#{w[:stdout]}\n#{w[:stderr]}"
      expect(engine(row)[:sentinel]).to be(true), "the engine did not report the sentinel: #{explain(row)}"
      expect(engine(row)[:dumps].size).to eq(w[:dumps].size), explain(row)
      expect(dump_verdicts(row)).not_to include(:unread), explain(row)
      expect(computed_kind(row)).to eq(row["parsed_state"].kind), explain(row)
      expect(engine(row)[:dumps]).to eq(row["dumps"]), explain(row) if row.key?("dumps")
      if row["parsed_state"].kind == :stale
        expect(row["program"]).not_to match(/\brescue\b/), "a stale row's program must not rescue what it reports"
        expect(fired_at(row)).to eq(Array(row["fires"]).sort), explain(row)
        expect(disagreement_failures(row)).to eq([]), explain(row)
      elsif row.key?("mutation")
        expect(control(row)[:dumps]).not_to eq(engine(row)[:dumps]),
                                             "the control (no mutation) answers the same: #{explain(row)}"
      end
    end
  end

  describe "non-vacuity" do
    it "holds every state" do
      expect(rows.map { |row| row["parsed_state"].kind }.uniq).to contain_exactly(:sound, :stale, :withheld)
    end

    # A silent row's state rests on its dumps, so it dumps the carrier it is about, or says why it cannot.
    it "dumps the carrier of every silent row" do
      silent = rows.reject { |row| row["parsed_state"].kind == :stale }
      blind = silent.reject { |row| row.key?("dumps") || !row["no_dump"].to_s.strip.empty? }
      expect(blind.map { |row| row["id"] }).to eq([])
    end

    # A silent row is live only if the engine's answer depends on the mutation: it names the mutation, whose
    # removal the per-row example shows moves the answer; or its dumps answer Ruby's value exactly; or it says why.
    it "gives every silent row a control" do
      silent = rows.reject { |row| row["parsed_state"].kind == :stale }
      uncontrolled = silent.reject do |row|
        row.key?("mutation") || exact_dumps?(row) || !row["no_control"].to_s.strip.empty?
      end
      expect(uncontrolled.map { |row| row["id"] }).to eq([])
    end

    it "pins the dump of every row that dumps, so a precision move is visible" do
      missing = rows.select { |row| row["program"].include?("dump_type(") && !row.key?("dumps") }
      expect(missing.map { |row| row["id"] }).to eq([])
    end

    # The issue's row list (#3555 § Scope): the closed issues whose seams a later slice deletes, the programme's
    # defects, the re-probes, the red team, the I7 routes and the open issues the design's issue map routes to a slice.
    it "carries a row from every source the matrix must cover" do
      cited = rows.flat_map { |row| Array(row["from"]) }.map(&:to_s).uniq
      expect(MutSoundnessMatrix.harness.fetch("required_sources").map(&:to_s) - cited).to eq([])
    end
  end

  # The design record's red-team table (docs/notes/20261202-v050-design-mut.md, Appendix A, column "Today"), cell for
  # cell: a row it measured silent is not stale today, and one it measured as a false positive is.
  describe "the red team's rerun table" do
    it "has its rows" do
      labels = rows.filter_map { |row| row["record"]&.split&.first }.uniq.sort
      expect(labels).to eq(MutSoundnessMatrix.harness.fetch("red_team_rows").sort)
    end

    MutSoundnessMatrix.rows.select { |row| row.key?("record") }.each do |row|
      it "#{row['record']} reproduces (#{row['id']})" do
        today = row["record"].split.last
        expect(today).to match(/\A(?:silent|FP)\z/)
        expect(computed_kind(row) == :stale).to eq(today == "FP"), explain(row)
      end
    end
  end

  # The reader the cells rest on: a literal answer is compared by value, a class-level one by class and element, and
  # anything it cannot read is `nil`, which fails a row rather than passing it.
  describe "the printed-type reader" do
    {
      ["[1, \"s\"]", "[1, \"s\"]"] => true, ["Array[1]", "[1, 2]"] => false, ["{}", "{1 => 1}"] => false,
      ["{ a: true, ?b: 1 }", "{a: true}"] => true, ["{ a: true }", "{a: true, b: 1}"] => false,
      ["{ a: true, ... }", "{a: true, b: 1}"] => true, ["Hash", "[1, 2]"] => false, ["\"a\"?", "nil"] => true,
      ["non-negative-int", "-1"] => false, ["Array[Dynamic[top] | Integer]", "[1, \"s\"]"] => true,
      ["Set[1]", "#<Set: {1}>"] => nil, %w[Foo 1] => nil
    }.each do |(described, inspected), admitted|
      it "#{described} against #{inspected} is #{admitted.inspect}" do
        expect(DescribedTypeAdmission.admits(described, inspected)).to eq(admitted)
      end
    end

    it "calls an answer gradual only through a gradual part" do
      gradual = ["Array", "Hash", "Dynamic[top]", "untyped", "Array[Dynamic[top] | Integer]", "{ a: 1, ... }"]
      expect(gradual.reject { |t| DescribedTypeAdmission.gradual?(t) }).to eq([])
      precise = ["Array[Integer?]", "String", "[1, 2]", "{ a: 1 }", "non-negative-int"]
      expect(precise.select { |t| DescribedTypeAdmission.gradual?(t) }).to eq([])
    end
  end

  # I5: an opaque use in place of a modelled mutation may only shrink the findings. A pair that breaks it today is a
  # stale cell on the opaque side, and must be pinned so.
  describe "I5 pairs" do
    MutSoundnessMatrix.rows.select { |row| row.key?("modelled") }.each do |row|
      it "#{row['id']} against #{row['modelled']}" do
        grown = fired_rules(row) - fired_rules(MutSoundnessMatrix.row(row["modelled"]))
        expect(row["parsed_state"].kind).to eq(:stale), explain(row) unless grown.empty?
      end
    end
  end
end
