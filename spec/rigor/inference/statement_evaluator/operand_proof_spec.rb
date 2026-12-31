# frozen_string_literal: true

require "spec_helper"

# Mirror of lib/rigor/inference/statement_evaluator/operand_proof.rb. What the `&&` / `||` rule concludes from the two
# walks is pinned through the evaluator in spec/rigor/inference/statement_evaluator_spec.rb and the doubt matrix.
RSpec.describe Rigor::Inference::StatementEvaluator::OperandProof do
  def parse(source) = Prism.parse(source, scopes: [%i[v w]]).value.statements.body.first

  describe ".bare_read?" do
    ["v", "(v)", "(w; v)", "begin v end", "if w then v end", "case w when 1 then v end", "w.a rescue v",
     "begin w.a rescue v end", "begin w.a; rescue K; v; rescue; 1; end", "begin w.a; rescue K; 1; rescue; v; end",
     "begin w.a; rescue K; 1; rescue w; 2; rescue; v; end", "begin w.a; rescue K; 1; rescue; 2; else v; end",
     "@v", "$v", "K"].each do |source|
      it "follows #{source} to a binding read" do
        expect(described_class.bare_read?(parse(source))).to be(true)
      end
    end

    ["v.a", "(v; w.a)", "1", "[v]", "if w then 1 end", "begin w.a; rescue; 1; end", "begin w.a; rescue K; end",
     "begin w.a; rescue K; v.a; rescue; 1; end", "begin w.a; rescue K; 1; rescue w; v.a; rescue; 2; else 3; end",
     "begin w.a; rescue K, v; 1; ensure v; end"].each do |source|
      it "finds none in #{source}" do
        expect(described_class.bare_read?(parse(source))).to be(false)
      end
    end
  end

  # The walk over the clauses runs once the left operand's type decides the operator.
  describe "a left operand with `rescue` clauses", type: :runner do
    # The clauses, and the type of `(begin … end) || 5`.
    {
      "one clause" => ["rescue ArgumentError; [1]", "5 | [1] | [Dynamic[top]]"],
      "two clauses" => ["rescue ArgumentError; [1]\nrescue; [2]", "5 | [1] | [2] | [Dynamic[top]]"],
      "three clauses" => ["rescue ArgumentError; [1]\nrescue TypeError; [2]\nrescue; [3]",
                          "5 | [1] | [2] | [3] | [Dynamic[top]]"],
      "an `ensure`" => ["rescue; [1]\nensure; puts(1)", "5 | [1] | [Dynamic[top]]"],
      "an `else` and an `ensure`" => ["rescue TypeError; [1]\nrescue; [2]\nelse [3]\nensure; puts(1)",
                                      "5 | [1] | [2] | [3]"]
    }.each do |form, (clauses, type)|
      { "||" => type, "&&" => "5" }.each do |operator, expected|
        it "is analysed with #{form} on the left of `#{operator}`" do
          source = <<~RUBY
            require "rigor/testing"
            include Rigor::Testing

            def m(x)
              dump_type((begin; [x]
              #{clauses}
              end) #{operator} 5)
            end
          RUBY
          expect(analyze(source).diagnostics.map(&:message)).to include("dump_type: #{expected}")
        end
      end
    end

    it "keeps the right operand where a later clause ends in a binding read" do
      source = <<~RUBY
        require "rigor/testing"
        include Rigor::Testing

        def m(x)
          v = [x].first.to_s
          dump_type((begin; "a".upcase; rescue TypeError; "b"; rescue; v; end) || 5)
        end
      RUBY
      expect(analyze(source).diagnostics.find { |d| d.rule == "dump.type" }.message).to include("5")
    end
  end

  describe "a left operand that is a call without a receiver", type: :runner do
    # The proof that a left operand decides `&&` / `||` types the receiver of the call it ends in; there is none here.
    {
      "a core method on the left of `||`" => 'format("%s", key) || "n"',
      "a core method on the left of `&&`" => 'sprintf("%s", key) && key',
      "`raise` on the left of `||`" => 'raise("x") || key',
      "a project method on the left of `&&`" => "names(key) && key"
    }.each do |form, operation|
      ["h = {}\n  h[:k] ||= 0", "return unless s =~ /(a)/"].each do |before|
        it "analyses the file past #{form}, after `#{before.lines.last.strip}`" do
          found = analyze(<<~RUBY).diagnostics
            def names(x) = [x]

            def m(s, key)
              #{before}
              y = #{operation}
              puts y
            end

            def later = 1.upcase
          RUBY
          expect(found.select { |d| d.severity == :error }.map(&:message)).to eq(["undefined method `upcase' for 1"])
        end
      end
    end
  end

  describe ".proof_carrying_call?" do
    let(:scope) { Rigor::Scope.empty.with_local(:v, Rigor::Type::Combinator.nominal_of("String")) }
    let(:evaluator) { Rigor::Inference::StatementEvaluator.new(scope: scope) }

    def proof?(source) = described_class.proof_carrying_call?(parse(source), scope, evaluator)

    it "takes a declared call on a receiver that cannot be a container or a write" do
      expect(proof?("v.length")).to be(true)
    end

    ["v", "v&.length", "[v].first", "(w = v).length", "v.no_such_method", "v.to_s", "length"].each do |source|
      it "declines #{source}" do
        expect(proof?(source)).to be(false)
      end
    end
  end
end
