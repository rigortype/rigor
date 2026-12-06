# frozen_string_literal: true

require "spec_helper"
require_relative "../support/run_point_matrix"

# ADR-138 slice R0 (#3779), gate G4: the run-point matrix, pinned at the engine's answers before any slice moves them.
# Every row of spec/fixtures/oracle_rows/run_point_matrix.yml is a correct Ruby program in which project code runs at a
# point the analysis may read as inert, run under CRuby and under the engine (135-M0's harness,
# spec/support/mut_soundness_matrix.rb). The cell is computed, then compared with the pinned state (H-F0,
# spec/support/oracle_rows.rb):
#
# - `stale(#N)`: Ruby refutes a finding (it took the arm a constant-condition finding says never runs, or ran a line
#   another finding says raises, in a program that rescues nothing), or a `dump_type` answers a type that rejects the
#   value Ruby printed. The row pins a
#   wrong answer to the issue that tracks it, and the pull request that fixes #N re-pins it.
# - `withheld(rule)`: no finding is refuted, and a `dump_type` admits Ruby's value only through a gradual part.
# - `sound`: neither. A sound row that fires is a positive control (`control: must-report`): Ruby confirms each
#   finding, and the row fails when the engine stops reporting it.
#
# Every finding is pinned by rule and line, on every row, so a slice that moves one shows it here.
RSpec.describe "the run-point matrix (ADR-138 R0)", type: :runner do
  include MutSoundnessMatrix
  include RunPointMatrix

  let(:rows) { RunPointMatrix.rows }

  RunPointMatrix.rows.each do |row|
    it "#{row['row']} is #{row['parsed_state']}#{' and must report' if row['control']}" do
      w = witness(row)
      expect(w[:ok]).to be(true), "Ruby did not run the program to its end:\n#{w[:stdout]}\n#{w[:stderr]}"
      expect(engine(row)[:sentinel]).to be(true), "the engine did not report the sentinel: #{explain(row)}"
      expect(engine(row)[:dumps].size).to eq(w[:dumps].size), explain(row)
      expect(dump_verdicts(row)).not_to include(:unread), explain(row)
      expect(finding_verdicts(row)).not_to include(:unjudged), explain(row)
      expect(reported_at(row)).to eq(Array(row["fires"]).sort), explain(row)
      expect(engine(row)[:dumps]).to eq(Array(row["dumps"])), explain(row)
      expect(cell(row)).to eq(row["parsed_state"].kind), explain(row)
    end
  end

  describe "non-vacuity" do
    it "holds a stale row, a silent sound row and a positive control" do
      expect(rows.map { |row| row["parsed_state"].kind }).to include(:stale, :sound)
      expect(rows.select { |row| row["control"] }.size).to be >= 5
      expect(rows.count { |row| row["parsed_state"].kind == :sound && !row.key?("fires") }).to be >= 5
    end

    # A sound row that fires is a control and says so, and a control fires: no finding passes as sound unnoticed.
    it "marks exactly the sound rows that fire as must-report" do
      firing = rows.select { |row| row["parsed_state"].kind == :sound && row.key?("fires") }
      expect(rows.select { |row| row["control"] }.map { |row| row["row"] }).to eq(firing.map { |row| row["row"] })
      expect(rows.filter_map { |row| row["control"] }.uniq).to eq(["must-report"])
    end

    # A silent row's state rests on its dumps alone, so it dumps the carrier it is about, with no exemption: a
    # row whose carrier is gradual (an untyped parameter, where no guard fact exists) then computes `withheld`, and
    # cannot be pinned `sound` on an answer no engine could get wrong.
    #
    # The one exemption is a silent row whose carrier is a Proc, which no dump can compare: it names the line of the
    # closure body (`body_line`), Ruby must have run that line, and no closure may open on it.
    it "dumps the carrier of every silent row" do
      blind = rows.reject { |row| row.key?("fires") || row.key?("dumps") }
      expect(blind.map { |row| row["row"] }).to eq(["cb-recursive-lambda"])
      blind.each do |row|
        line = MutSoundnessMatrix::HEADER.lines.size + row.fetch("prelude_lines") + row.fetch("body_line")
        expect(witness(row)[:coverage].fetch("lines")[line - 1].to_i).to be_positive, explain(row)
        expect(closure_opens_on?(program_of(row), line)).to be(false)
      end
    end

    it "pins no silent row sound on a gradual answer" do
      silent = rows.select { |row| row["parsed_state"].kind == :sound && !row.key?("fires") }
      gradual = silent.select { |row| Array(row["dumps"]).any? { |answer| DescribedTypeAdmission.gradual?(answer) } }
      expect(gradual.map { |row| row["row"] }).to eq([])
    end

    it "pins a wrong answer for every issue of the family" do
      stale = rows.filter_map { |row| row["parsed_state"].issue }.uniq
      expect(RunPointMatrix.harness.fetch("required_sources") - stale).to eq([])
    end

    it "holds a row of every fact class, and a row of no other" do
      expect(rows.map { |row| row["class"] }.uniq.sort).to eq(RunPointMatrix.harness.fetch("classes").sort)
    end

    # #3755's spellings: each runs the holder's code through a method the statement does not spell, and each is
    # the one false always-falsey finding on the re-check.
    it "pins every conversion spelling of a local a project object holds" do
      spelled = rows.select { |row| row["row"].start_with?("lc-holder-") && row["parsed_state"].issue == 3755 }
      expect(spelled.size).to eq(25)
      expect(spelled.map { |row| row["fires"].map { |finding| finding.split("@").first } }.uniq)
        .to eq([["flow.always-truthy-condition"]])
    end
  end

  # The verdict a positive control rests on, against a witness written by hand.
  describe "a finding's verdict" do
    let(:coverage) do
      { "lines" => [1, 1, 0],
        "branches" => [{ "type" => "if", "line" => 2, "arms" => { "then" => 0, "else" => 1 } }] }
    end

    it "confirms a constant condition whose other arm Ruby never took, and refutes one Ruby took" do
      expect(condition_verdict(coverage, 2, "condition is always falsey")).to eq(:confirmed)
      expect(condition_verdict(coverage, 2, "condition is always truthy")).to eq(:refuted)
    end

    it "leaves a line without branch counts unjudged" do
      expect(condition_verdict(coverage, 1, "condition is always falsey")).to eq(:unjudged)
    end

    # Coverage counts the line a closure is written on when the closure is made. A body that never runs must not
    # refute (or confirm) a finding inside it through that count.
    it "leaves a raise finding on the line a closure opens on unjudged" do
      never_called = { "id" => "run-point:harness-closure-line", "prelude_lines" => 0, "program" => <<~RUBY }
        def probe
          handler = nil
          proc { handler.upcase }
        end
        probe
      RUBY
      expect(engine(never_called)[:fires].map { |_, rule, _| rule }).to eq(["call.undefined-method"])
      expect(finding_verdicts(never_called)).to eq([:unjudged])
    end

    it "reads a closure's opening line off the source" do
      source = "f = proc do\n  x.y\nend\ng = -> { x.y }\n"
      expect([1, 2, 4].map { |line| closure_opens_on?(source, line) }).to eq([true, false, true])
    end
  end
end
