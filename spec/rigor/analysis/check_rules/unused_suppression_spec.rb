# frozen_string_literal: true

require "spec_helper"

# Issue #2545 — {CheckRules::UnusedSuppression} on plain data: Prism comments and hand-built diagnostics, no runner.
# `suppression_spec.rb` pins the same rule end to end, and `suppression_unused_run_shapes_spec.rb` across run shapes.
RSpec.describe Rigor::Analysis::CheckRules::UnusedSuppression do
  def comments_of(source)
    Prism.parse(source).comments
  end

  def diagnostic(line:, rule:)
    Rigor::Analysis::Diagnostic.new(path: "a.rb", line: line, column: 1, message: "m", severity: :error, rule: rule)
  end

  describe ".unused_suppression_diagnostics" do
    def unused(source, produced: [], inactive: Set.new)
      described_class.unused_suppression_diagnostics(
        "a.rb", comments_of(source), produced: produced, inactive_rules: inactive
      )
    end

    it "reports a line marker whose rule produced nothing on its line, and not one whose rule did" do
      row = diagnostic(line: 1, rule: "call.undefined-method")

      expect(unused("x # rigor:disable call.undefined-method\n").map(&:rule)).to eq(["suppression.unused"])
      expect(unused("x # rigor:disable call.undefined-method\n", produced: [row])).to be_empty
    end

    it "credits a line marker only with a row on its own line" do
      row = diagnostic(line: 2, rule: "call.undefined-method")

      expect(unused("x # rigor:disable call.undefined-method\ny\n", produced: [row]).map(&:line)).to eq([1])
    end

    it "credits a file marker with a row on any line" do
      row = diagnostic(line: 9, rule: "call.undefined-method")

      expect(unused("# rigor:disable-file call.undefined-method\n", produced: [row])).to be_empty
      expect(unused("# rigor:disable-file call.undefined-method\n").map(&:line)).to eq([1])
    end

    it "reports only the idle token of a marker, at that token's column" do
      row = diagnostic(line: 1, rule: "call.undefined-method")
      rows = unused("x # rigor:disable call.undefined-method, call.wrong-arity\n", produced: [row])

      expect(rows.map(&:column)).to eq([42])
      expect(rows.first.message).to include("`call.wrong-arity`")
      expect(rows.first.message).not_to include("undefined-method")
    end

    it "reports a marker whose every token is idle once, at the comment" do
      rows = unused("x # rigor:disable call.undefined-method, call.wrong-arity\n")

      expect(rows.map(&:column)).to eq([3])
      expect(rows.first.message).to include("`call.undefined-method` or `call.wrong-arity`")
    end

    it "stays silent for a rule that cannot report in the run" do
      inactive = Set["call.wrong-arity"]

      expect(unused("x # rigor:disable call.wrong-arity\n", inactive: inactive)).to be_empty
      expect(unused("x # rigor:disable call.undefined-method\n", inactive: inactive).size).to eq(1)
    end

    it "is off when the caller does not know the run's inactive rules or the rule itself is inactive" do
      expect(unused("x # rigor:disable call.wrong-arity\n", inactive: nil)).to be_empty
      expect(unused("x # rigor:disable call.wrong-arity\n", inactive: Set["suppression.unused"])).to be_empty
    end

    it "never reports `all`, a `plugin.` token, `pre-eval`, an unknown token or an unknowable rule" do
      %w[all plugin.x.rule plugin.api-surface pre-eval rbs.coverage.missing-gem call.undefined-metod
         effect.envelope-exceeded rbs.contradicting-signature call.self-undefined-method
         suppression.unused].each do |token|
        expect(unused("x # rigor:disable #{token}\n")).to be_empty, token
      end
    end

    # #409 — `effect.annotations-unchecked` is retired and never fires, but its id stays known so the markers that
    # silenced it keep loading on upgrade. Reporting each of them as unused would turn the retirement into new rows.
    it "never reports a line or file marker naming the retired effect.annotations-unchecked" do
      expect(unused("x # rigor:disable effect.annotations-unchecked\n")).to be_empty
      expect(unused("# rigor:disable-file effect.annotations-unchecked\nx\n")).to be_empty
    end

    it "reports a family only when every member can be judged and none fired" do
      expect(unused("x # rigor:disable flow\n").size).to eq(1)
      expect(unused("x # rigor:disable flow\n", inactive: Set["flow.dead-assignment"])).to be_empty
      expect(unused("x # rigor:disable flow\n", produced: [diagnostic(line: 1, rule: "flow.dead-assignment")]))
        .to be_empty
      %w[call effect suppression].each { |family| expect(unused("x # rigor:disable #{family}\n")).to be_empty }
    end

    it "is silenced by a marker naming `suppression.unused`, never by `all` or the `suppression` family" do
      expect(unused("x # rigor:disable call.wrong-arity, suppression.unused\n")).to be_empty
      expect(unused("# rigor:disable-file suppression.unused\nx # rigor:disable call.wrong-arity\n")).to be_empty
      expect(unused("x # rigor:disable call.wrong-arity, all\n").size).to eq(1)
      expect(unused("# rigor:disable-file all\nx # rigor:disable call.wrong-arity\n").size).to eq(1)
      expect(unused("x # rigor:disable call.wrong-arity, suppression\n").size).to eq(1)
    end
  end

  describe ".inactive_rules" do
    def inactive(data)
      described_class.inactive_rules(Rigor::Configuration.new(data))
    end

    it "holds the rules `disable:` or the severity resolution turns off, and nothing else by default" do
      expect(inactive({})).to include("call.self-undefined-method", "static.value-use.void")
      expect(inactive({})).not_to include("call.wrong-arity", "suppression.unused")
      expect(inactive("disable" => ["flow"])).to include("flow.dead-assignment")
      expect(inactive("severity_overrides" => { "call.wrong-arity" => "off" })).to include("call.wrong-arity")
    end

    it "holds the deprecation rules unless a stated Ruby runs them" do
      expect(inactive({})).to include("call.deprecated-ruby2-keywords", "call.deprecated-string-crypt")
      expect(inactive("target_ruby" => "4.1"))
        .not_to include("call.deprecated-ruby2-keywords", "call.deprecated-string-crypt")
    end
  end
end
