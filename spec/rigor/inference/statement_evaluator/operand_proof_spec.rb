# frozen_string_literal: true

require "spec_helper"

# Mirror of lib/rigor/inference/statement_evaluator/operand_proof.rb. What the `&&` / `||` rule concludes from the two
# walks is pinned through the evaluator in spec/rigor/inference/statement_evaluator_spec.rb and the doubt matrix.
RSpec.describe Rigor::Inference::StatementEvaluator::OperandProof do
  def parse(source) = Prism.parse(source, scopes: [%i[v w]]).value.statements.body.first

  describe ".bare_read?" do
    ["v", "(v)", "(w; v)", "begin v end", "if w then v end", "case w when 1 then v end", "w.a rescue v",
     "begin w.a rescue v end", "@v", "$v", "K"].each do |source|
      it "follows #{source} to a binding read" do
        expect(described_class.bare_read?(parse(source))).to be(true)
      end
    end

    ["v.a", "(v; w.a)", "1", "[v]", "if w then 1 end"].each do |source|
      it "finds none in #{source}" do
        expect(described_class.bare_read?(parse(source))).to be(false)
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
