# frozen_string_literal: true

require "spec_helper"

# Issue #3751 — a `->` lambda body runs on every `.call` and a captured local keeps its mutations between calls, so
# a predicate folded from the facts at capture time is a false positive. The flow collectors skip a conditional inside
# a `proc { }` or block body; the lambda body is skipped the same way. The value half (typing the body from the facts
# that hold when it runs) is #3759 and is not pinned here.
RSpec.describe "flow rules skip a lambda body like a block body (#3751)", type: :runner do
  def flow_rules(source)
    analyze(source).diagnostics.map(&:qualified_rule).grep(/\Aflow\./)
  end

  let(:captured) do
    <<~RUBY
      def lam_size
        xs = [:a]
        f = %<callee>s { return :empty if xs.size == 0; xs.pop }
        [f.call, f.call]
      end
    RUBY
  end

  it "stays silent on the capture-time predicate in a proc body (the control)" do
    expect(flow_rules(format(captured, callee: "proc"))).to eq([])
  end

  it "stays silent on the same predicate in a -> lambda body" do
    expect(flow_rules(format(captured, callee: "->"))).to eq([])
  end

  it "stays silent on an unreachable-clause shape in a -> lambda body" do
    source = <<~RUBY
      def lam_case
        x = 1
        f = -> { case x when String then 1 else 2 end }
        x = "s"
        f.call
      end
    RUBY
    expect(flow_rules(source)).to eq([])
  end

  it "still reports a control outside the lambda" do
    source = <<~RUBY
      def outside
        n = 1
        f = -> { 2 }
        return :one if n == 1
        f.call
      end
    RUBY
    expect(flow_rules(source)).to eq(["flow.always-truthy-condition"])
  end
end
