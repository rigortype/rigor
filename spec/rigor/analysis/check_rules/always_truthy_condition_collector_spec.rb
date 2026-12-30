# frozen_string_literal: true

require "spec_helper"

# ADR-116 WD1 / C4 — {CheckRules::AlwaysTruthyConditionCollector.diagnostics}, the collector's message builder, on the
# results of a parsed snippet: no runner. `collector_diagnostic_builders_spec.rb` pins the same builder through the
# whole run.
#
# Mutation-proved: each guard line of the builder was blanked in turn and an example here failed. It has none.
# The #4324 block was mutation-proved against the peeling in `defensive_predicate?`.
RSpec.describe Rigor::Analysis::CheckRules::AlwaysTruthyConditionCollector do
  def rows(source)
    program = Prism.parse(source).value
    scope_index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)
    results = described_class.new(scope_index).collect(program)
    described_class.diagnostics("mem.rb", results)
  end

  it "builds a warning at the predicate, with the truthy polarity" do
    row = rows("x = 1\nif x\n  1\nend\n").first

    expect([row.rule, row.severity, row.path, row.line, row.column, row.message]).to eq(
      [Rigor::Analysis::CheckRules::RULE_ALWAYS_TRUTHY_CONDITION, :warning, "mem.rb", 2, 4,
       "condition is always truthy (the surrounding flow proves it folds to a constant)"]
    )
  end

  it "threads the falsey polarity into the message" do
    expect(rows("x = nil\nunless x\n  1\nend\n").map(&:message)).to eq(
      ["condition is always falsey (the surrounding flow proves it folds to a constant)"]
    )
  end

  it "builds nothing from no results" do
    expect(described_class.diagnostics("mem.rb", [])).to eq([])
  end

  # #4324 — the defensive-predicate skip holds through parentheses and negation. Each row is paired with the same
  # program over `n == nil`, a comparison that is not on the list, so the silence is not a missing fold.
  describe "a defensive predicate behind parentheses or a negation" do
    # [condition, whether Ruby takes it as true with `n = "1"`, the reports of its control where that is not 1]
    conditions = [
      ["(n.nil?)", false],
      ["((n.nil?))", false],
      ["!n.nil?", true],
      ["not n.nil?", true],
      # The control is a list that writes what its last statement reads, so the type of the list may be stale and no
      # rule reports on it (#4145). `n == nil` is false in Ruby too: that true report is given up on purpose. The
      # examples after these pin the same control without the write, which is reported.
      ["(n = 1.to_s; n.nil?)", false, 0],
      ["!(n.nil?)", true],
      ["(!n.nil?)", true],
      ["!!n.nil?", false],
      ["not(n.nil?)", true],
      ["(n.empty?)", false]
    ]
    # Each form with what it prints when the condition is true and when it is false.
    forms = {
      "if" => ["if %s\n  puts 'y'\nelse\n  puts 'n'\nend", "y\n", "n\n"],
      "unless" => ["unless %s\n  puts 'y'\nelse\n  puts 'n'\nend", "n\n", "y\n"],
      "a ternary" => ["puts((%s) ? 'y' : 'n')", "y\n", "n\n"],
      "a modifier if" => ["puts 'y' if %s", "y\n", ""],
      "a modifier unless" => ["puts 'y' unless %s", "", "y\n"]
    }

    conditions.each do |condition, truth, control_rows = 1|
      forms.each do |form, (template, when_true, when_false)|
        it "is silent for `#{condition}` in #{form}" do
          source = "n = 1.to_s\n#{format(template, condition)}\n"
          control = source.gsub("n.nil?", "n == nil").gsub("n.empty?", "n == nil")

          expect { Module.new.module_eval(source) }.to output(truth ? when_true : when_false).to_stdout
          expect(rows(source)).to eq([])
          expect(rows(control).size).to eq(control_rows)
        end
      end
    end

    forms.each do |form, (template, _when_true, when_false)|
      it "reports `(n == nil)`, a list without a write, in #{form}" do
        source = "n = 1.to_s\n#{format(template, '(n == nil)')}\n"

        expect { Module.new.module_eval(source) }.to output(when_false).to_stdout
        expect(rows(source).size).to eq(1)
      end
    end

    # Each prints what the comment says under Ruby; the report is the same as before #4324.
    {
      "(1 == 2)" => 1, # nothing
      "!1.positive?" => 1, # nothing
      "(n.nil? && true)" => 1, # nothing
      "(n.nil? || false)" => 1, # nothing
      "!(n.nil? && true)" => 1, # y
      "(n.nil?; 1 == 2)" => 1, # nothing
      "()" => 1, # nothing
      "(begin; n.nil?; end)" => 1, # nothing
      "(true ? n.nil? : false)" => 1, # nothing
      "n.nil?.!(1)" => 1, # raises ArgumentError: a `!` with an argument is not a negation
      "n.nil?.to_s" => 1 # y
    }.each do |condition, count|
      it "keeps its answer for `#{condition}`" do
        expect(rows("n = 1.to_s\nputs 'y' if #{condition}\n").size).to eq(count)
      end
    end

    it "keeps the report on a local that holds the predicate's result" do
      # Ruby prints nothing.
      expect(rows("n = 1.to_s\nr = n.nil?\nputs 'y' if (r)\n").size).to eq(1)
    end
  end

  it "keeps the per-result builder private" do
    expect(described_class.respond_to?(:build_always_truthy_condition_diagnostic)).to be(false)
  end
end
