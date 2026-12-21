# frozen_string_literal: true

require "spec_helper"
require "prism"

# Ruby 4.1's `&nil` (Prism 2.x's `NoBlockParameterNode`) declares that a method takes no block and has no `name`.
# Every reader of a def's block parameter goes through {Rigor::Source::BlockParameter} and reads `&nil` as no block
# parameter. Before it did, each `block&.name` read raised `NoMethodError` on such a def.
RSpec.describe Rigor::Source::BlockParameter do
  def def_node(source, version: "4.0") = Prism.parse(source, version: version).value.statements.body.last

  it "answers the named and the anonymous `&`, and nothing for a list without one" do
    expect(described_class.of(def_node("def m(&blk) = 1").parameters)).to be_a(Prism::BlockParameterNode)
    expect(described_class.name_of(def_node("def m(&blk) = 1").parameters)).to eq(:blk)
    expect(described_class.of(def_node("def m(&) = 1").parameters)).to be_a(Prism::BlockParameterNode)
    expect(described_class.name_of(def_node("def m(&) = 1").parameters)).to be_nil
    expect(described_class.of(def_node("def m(a) = 1").parameters)).to be_nil
    expect(described_class.of(def_node("def m = 1").parameters)).to be_nil
  end

  context "with `&nil` (Prism 2.x, target Ruby 4.1)" do
    before do
      skip "prism 1.x does not parse `&nil`" unless Prism.const_defined?(:NoBlockParameterNode, false)
    end

    let(:no_block) { def_node("def m(s, &nil)\n  3.times { yield s }\nend\n", version: "4.1") }
    let(:without) { def_node("def m(s)\n  3.times { yield s }\nend\n", version: "4.1") }
    let(:scope) { Rigor::Scope.empty(environment: Rigor::Environment.default) }

    it "reads `&nil` as no block parameter" do
      expect(no_block.parameters.block).to be_a(Prism::NoBlockParameterNode)
      expect(described_class.of(no_block.parameters)).to be_nil
      expect(described_class.name_of(no_block.parameters)).to be_nil
    end

    it "lets the block-run count read the def as it reads one with no block parameter" do
      expect(Rigor::Inference::BlockRunCount.may_repeat?(no_block, scope)).to be(true)
      expect(Rigor::Inference::BlockRunCount.may_repeat?(without, scope)).to be(true)
    end

    # The `yield` runs the caller's block, which may rebind the match globals, so a self call after it falls back
    # whatever the block parameter is; `$_` has no such reader. A body that only calls a helper with `s` hands on
    # no block, and `&nil` names none to forward.
    it "lets a match-rebinding frame read `&nil` as no block to forward" do
      frame = ->(node) { Rigor::Inference::MatchRebinding::Frame.new(node.body, node.parameters) }
      helper = def_node("def m(s, &nil)\n  helper(s)\nend\n", version: "4.1")

      expect([frame.call(no_block).self_call_fallback?(scope), frame.call(no_block).last_line_fallback?(scope)])
        .to eq([true, false])
      expect([frame.call(helper).self_call_fallback?(scope), frame.call(helper).last_line_fallback?(scope)])
        .to eq([false, false])
    end

    it "lets the effects scanner summarise the def instead of failing it soft" do
      root = Prism.parse("class W\n  def m(a, &nil)\n    @a = a\n  end\nend\n", version: "4.1").value
      summary = Rigor::Effects::Scanner.scan(root: root, path: "w.rb", calls: {}.compare_by_identity).summaries["W#m"]

      expect(summary.causes).not_to include("collector-error")
      expect(summary.exhaustive?).to be(true)
    end
  end
end
