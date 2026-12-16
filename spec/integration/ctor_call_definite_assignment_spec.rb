# frozen_string_literal: true

require "spec_helper"

# ADR-58 WD3 amendment (#4011). An ivar `initialize` definitely assigns through an unconditional call of a method of
# its class is a constructor write, as a direct `@x = v` in `initialize` is: a sibling method's read carries no
# read-before-write `nil`. Each pair below is a direct-write control and the same class reaching the write through a
# call; the two must report the same rows. Before the amendment the call-side class read `0?`, which silenced the
# undefined-method and always-truthy rows the control reports, and failed a declared non-nil return.
RSpec.describe "ctor definite assignment through a same-class call (#4011)", type: :runner do
  # Each row as its rule and the source line it sits on, so the two classes compare despite their line offsets.
  def rows(source)
    lines = source.lines
    analyze(files: { "code.rb" => source }).diagnostics
                                            .map { |d| [d.rule.to_s, lines[d.line - 1].strip] }.sort
  end

  it "reports at parity with a direct constructor write" do
    direct = <<~RUBY
      class Direct
        def initialize = @n = 0
        def use
          @n.nope
          puts 1 if @n
        end
      end
    RUBY
    via_call = <<~RUBY
      class ViaCall
        def initialize = reset
        def reset = @n = 0
        def use
          @n.nope
          puts 1 if @n
        end
      end
    RUBY

    expect(rows(via_call)).to eq(rows(direct))
    expect(rows(direct)).to eq([["call.undefined-method", "@n.nope"], ["flow.always-truthy-condition", "puts 1 if @n"]])
  end

  it "keeps the `nil` when `initialize` may skip the call, so neither row fires" do
    source = <<~RUBY
      class Maybe
        def initialize(a) = (reset if a)
        def reset = @n = 0
        def use
          @n.nope
          puts 1 if @n
        end
      end
    RUBY

    expect(rows(source)).to eq([])
  end
end
