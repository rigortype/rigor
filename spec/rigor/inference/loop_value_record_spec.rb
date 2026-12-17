# frozen_string_literal: true

require "spec_helper"

# Which scope a record answers: the very one it was evaluated from. `Scope#==` leaves several fields out, so it does not
# decide that, and a scope that only holds the same state is not answered either: reading an operand-position clause
# back by its state is #TBD-operand's (ADR-139 R2).
RSpec.describe Rigor::Inference::LoopValueRecord do
  let(:node) { Prism.parse("[(s rescue 1)]").value }
  let(:type) { Rigor::Type::Combinator.constant_of(1) }
  let(:scope) { Rigor::Scope.empty.with_local(:s, type) }
  let(:same_state) { Rigor::Scope.empty.with_local(:s, Rigor::Type::Combinator.constant_of(1)) }

  it "answers the scope it was evaluated from" do
    described_class.conditional(node, scope, type)
    expect(described_class.fetch(node, scope)).to equal(type)
    expect(described_class.fetch(node, same_state)).to be_nil
  end

  it "answers no scope of the same state" do
    described_class.conditional(node, scope, type)
    expect(described_class.fetch(node, same_state)).to be_nil
  end

  it "answers no scope that differs in a binding or in a field `Scope#==` leaves out" do
    described_class.conditional(node, scope, type)
    framed = same_state.with_match_frame(node)
    expect(framed).to eq(scope)
    expect(described_class.fetch(node, framed)).to be_nil
    expect(described_class.fetch(node, same_state.with_local(:t, type))).to be_nil
  end
end
