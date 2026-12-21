# frozen_string_literal: true

# Issue #2925 — a `Kernel#loop` block runs again after it completes, so a write in it reaches the next pass's reads.
# The block takes the ADR-56 write-back `each` / `times` take: every pass enters at the join of the pre-loop binding
# and what a pass leaves. A project method named `loop` is not `Kernel#loop`, and keeps its one-pass reading.
require "spec_helper"

RSpec.describe "a Kernel#loop block joins each pass into the next (#2925)", type: :runner do
  def diagnostics(source)
    analyze("require \"rigor/testing\"\ninclude Rigor::Testing\n#{source}")
      .diagnostics.map { |d| [d.qualified_rule, d.message] }
  end

  {
    "a receiver-less `loop do`" => "loop do",
    "a `loop { }` brace block" => "loop {",
    "`Kernel.loop`" => "Kernel.loop do",
    "`self.loop`" => "self.loop do"
  }.each do |shape, opener|
    it "reads a later pass's write at the top of #{shape}" do
      closer = opener.end_with?("{") ? "}" : "end"
      source = <<~RUBY
        def f(s)
          x = "a" + s
          #{opener}
            assert_type("2 | String", x)
            x = 2
          #{closer}
        end
      RUBY
      expect(diagnostics(source)).to eq([])
    end
  end

  it "reads the nil a pass stores into a guard it breaks on" do
    source = <<~RUBY
      def f
        x = ENV.fetch("A")
        loop do
          px = x
          assert_type("String?", px)
          x = nil
          break unless px
        end
      end
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "joins an instance variable the body rebinds, as an `each` body does" do
    source = <<~RUBY
      class Counter
        def run
          @n = 0
          loop do
            assert_type("0 | Integer", @n)
            @n += 1
            break if @n > 3
          end
        end
      end
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "reports a later pass's value a literal-typed parameter rejects" do
    sig = { "sink.rbs" => "class Sink\n  def num: (1 | 2) -> void\nend\n" }
    source = "def f\n  x = 1\n  loop do\n    Sink.new.num(x)\n    x = 3\n  end\nend\n"
    rules = analyze(source, sig: sig).diagnostics.map(&:qualified_rule)
    expect(rules).to include("call.argument-type-mismatch")
  end

  it "keeps a break value, a StopIteration ending and a blockless loop's Enumerator" do
    source = <<~RUBY
      e = [1].each
      n = 0
      r = loop do
        n = e.next
      end
      assert_type("Dynamic[top]", r)
      v = loop do
        break 5
      end
      assert_type("5", v)
      assert_type("Enumerator[nil, bot]", loop)
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "keeps a project `loop` method on a one-pass reading" do
    source = <<~RUBY
      class Job
        def loop = yield
        def f(s)
          x = "a" + s
          loop do
            assert_type("String", x)
            x.upcase
            x = 2
          end
        end
      end
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "keeps a top-level `def loop` on a one-pass reading" do
    source = <<~RUBY
      def loop = yield
      def f(s)
        x = "a" + s
        loop do
          assert_type("String", x)
          x.upcase
          x = 2
        end
      end
    RUBY
    expect(diagnostics(source)).to eq([])
  end
end
