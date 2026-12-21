# frozen_string_literal: true

require "spec_helper"
require "prism"

# Ruby 4.1's `&nil` (Prism 2.x's `NoBlockParameterNode`) declares that a method takes no block.
# {Rigor::Source::BlockParameter} reads it as no block parameter; this is that reading end to end, `rigor check` with
# `target_ruby: "4.1"`. Each fixture reached a `block&.name` read that raised before the reader went through it.
RSpec.describe "a def with `&nil` under `rigor check`", type: :runner do
  before do
    skip "prism 1.x does not parse `&nil`" unless Prism.const_defined?(:NoBlockParameterNode, false)
  end

  def messages(source)
    analyze(files: { "code.rb" => source }, config: { "target_ruby" => "4.1" }).diagnostics.map(&:message)
  end

  it "binds the parameters and types the body, so a call on the result reports" do
    expect(messages(<<~RUBY)).to include("undefined method `undefined_a' for 2")
      class NB
        def plain(a, &nil)
          a + 1
        end
      end

      nb = NB.new
      nb.plain(1).undefined_a
    RUBY
  end

  it "reads a def that combines `&nil` with `=~` without an internal error" do
    expect(messages(<<~RUBY)).to eq([])
      class NB
        def m(s, &nil)
          return unless s =~ /(?<word>\w+)/

          word
        end
      end
    RUBY
  end

  # The rule reads every project `def` of the callee's name; `A.run`'s `&nil` hands no block on, so `B.run`'s
  # block runs with `main` as `self` and the bare call is still a top-level one.
  it "lets call.unresolved-toplevel read a same-named `&nil` def as one that does not rebind the block" do
    expect(messages(<<~RUBY).grep(/undefined_thing/).size).to eq(1)
      class A
        def self.run(&nil) = 1
      end

      class B
        def self.run = yield
      end

      B.run { undefined_thing }
    RUBY
  end

  # A recursive call that hands a proc on with `&o` re-enters the def. The re-entry check asks whether that block
  # is the def's own; `&nil` names none, so it is not, and the re-entry answers `Dynamic[top]` beside the base
  # case's `1` (Ruby: 1). A reader that took `&nil` for a block parameter raised there, which the call rung
  # swallows into the same `Dynamic[top]`, so the internal raise is what this example also watches.
  it "types a recursion that hands another proc on from a `&nil` def without an internal raise" do
    raised = []
    trace = TracePoint.new(:raise) do |point|
      raised << point.raised_exception.message if point.raised_exception.message.include?("NoBlockParameterNode")
    end
    source = <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      def coin = [true, false].sample

      class R
        def f(x, o, &nil) = coin ? x : f(x, o, &o)
      end

      Rigor.dump_type(R.new.f(1, nil))
    RUBY

    found = trace.enable { messages(source) }

    expect(found).to include("dump_type: 1 | Dynamic[top]")
    expect(raised).to eq([])
  end
end
