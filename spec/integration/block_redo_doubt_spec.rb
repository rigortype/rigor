# frozen_string_literal: true

# Issue #4139 — a `redo` in a block or lambda body runs the body again without yielding, and no block pass follows
# that edge. The types stay as the passes leave them; a captured local or instance variable the body writes takes a
# mark that withholds a report on it. Each comment gives what Ruby 4.0 does.
require "spec_helper"

RSpec.describe "a `redo` in a block body withholds reports on what the body writes (#4139)", type: :runner do
  def diagnostics(source)
    analyze("require \"rigor/testing\"\ninclude Rigor::Testing\n#{source}").diagnostics
  end

  def reported(source)
    diagnostics(source).map(&:qualified_rule).grep(/\A(?:flow|call)\./)
  end

  # `x` holds `nil` until the body writes `"s"` and runs again.
  def redone(after:, before: "x = nil", write: "x = \"s\"")
    <<~RUBY
      def m
        #{before}
        [1].each do
          if x.nil?
            #{write}
            redo
          end
        end
        #{after}
      end
      m
    RUBY
  end

  it "reports no condition on the issue's program" do
    # Ruby prints "five".
    source = <<~RUBY
      x = 0
      [1].each do
        if x == 0
          x = 5
          redo
        end
      end
      puts "five" if x == 5
    RUBY
    expect(reported(source)).to eq([])
  end

  # `n == 1` holds only on the pass the `redo` starts, where `x` is `"s"`.
  def read_in_the_body(open:, close:)
    <<~RUBY
      x = nil
      n = 0
      #{open}
        x.upcase if n == 1
        if n == 0
          n = 1
          x = "s"
          redo
        end
        1
      #{close}
    RUBY
  end

  it "reports no call inside the body, before the write" do
    # Ruby raises nothing.
    expect(reported(read_in_the_body(open: "[1].each do", close: "end"))).to eq([])
  end

  it "reports no call inside a block read as a value" do
    # Ruby raises nothing.
    expect(reported(read_in_the_body(open: "p([1].map do", close: "end.size)"))).to eq([])
  end

  it "reports no dead clause over what the body writes" do
    # Ruby prints "s".
    source = <<~RUBY
      x = 0
      [1].each do
        if x == 0
          x = 5
          redo
        end
      end
      case x
      when String then puts "s"
      else puts "other"
      end
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reports no condition on a value bound from a marked local" do
    # Ruby prints "five".
    source = <<~RUBY
      x = 0
      [1].each do
        if x == 0
          x = 5
          redo
        end
      end
      y = x
      puts "five" if y == 5
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reports no undefined method on a marked local" do
    # Ruby raises nothing.
    expect(reported(redone(after: "x.upcase"))).to eq([])
  end

  it "reports no argument mismatch on a marked local" do
    # Ruby raises nothing.
    expect(reported(redone(after: "\"a\" + x"))).to eq([])
  end

  it "reports no possible `nil` receiver on a marked local, a mark one arm of a join holds included" do
    # Ruby raises nothing.
    source = <<~RUBY
      def m(flag)
        x = flag ? "s" : nil
        n = 0
        [1].each do
          if n == 0
            n = 1
            x = "t"
            redo
          end
        end
        x.upcase
      end
      m(false)
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reads a marked instance variable as a marked local" do
    # Ruby raises nothing.
    source = <<~RUBY
      class RedoHolder
        def m
          @x = nil
          [1].each do
            if @x.nil?
              @x = "s"
              redo
            end
          end
          @x.upcase
          "a" + @x
        end
      end
      RedoHolder.new.m
    RUBY
    expect(reported(source)).to eq([])
  end

  it "carries a `redo` mark to the value bound from a marked local" do
    # Ruby raises nothing.
    expect(reported(redone(after: "y = x\n  y.upcase"))).to eq([])
  end

  it "keeps the `redo` mark where a join meets a slot's mark" do
    # Ruby raises nothing: `m(true)` keeps the block's `"s"`.
    source = <<~RUBY
      def wr(h) = h[:k] = nil
      def m(flag)
        x = nil
        [1].each do
          if x.nil?
            x = "s"
            redo
          end
        end
        h = {}
        h[:k] ||= "t"
        wr(h.itself)
        if flag
          p x
        else
          x = h[:k]
        end
        x.upcase
      end
      m(true)
    RUBY
    expect(reported(source)).to eq([])
  end

  it "drops the mark at a plain write that follows the block" do
    # Ruby prints nothing: `x` is 1.
    source = redone(after: "x = 1\n  puts 2 if x == 2")
    expect(reported(source)).to eq(["flow.always-truthy-condition"])
  end

  it "gives a plain write of a slot's value the slot's mark in place of the `redo` one" do
    # Ruby raises NoMethodError: `x` is 1.
    source = <<~RUBY
      def wr(h) = h[:k] = 1
      def m
        x = nil
        [1].each do
          if x.nil?
            x = "s"
            redo
          end
        end
        h = {}
        h[:k] ||= 0
        wr(h.itself)
        x = h[:k]
        x.upcase
      end
      m
    RUBY
    expect(reported(source)).to eq(["call.undefined-method"])
  end

  it "carries a mark set in a nested block out of the blocks around it" do
    # Ruby raises nothing.
    source = <<~RUBY
      x = nil
      @y = nil
      [1].each do
        [2].each do
          if x.nil?
            x = "s"
            @y = "t"
            redo
          end
        end
      end
      x.upcase
      @y.upcase
    RUBY
    expect(reported(source)).to eq([])
  end

  it "carries a mark set in an endless loop out at its `break`" do
    # Ruby raises nothing.
    source = <<~RUBY
      x = nil
      n = 0
      while true
        n += 1
        if n > 1
          [1].each do
            if x.nil?
              x = "s"
              redo
            end
          end
          break
        end
      end
      x.upcase
    RUBY
    expect(reported(source)).to eq([])
  end

  it "carries a mark out of a block at its `break`" do
    # Ruby raises nothing.
    source = <<~RUBY
      x = nil
      [1].each do
        if x.nil?
          [1].each do
            if x.nil?
              x = "s"
              redo
            end
          end
          break
        end
      end
      x.upcase
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reports no argument mismatch over a marked receiver" do
    # Ruby raises nothing: `x` is a Hash.
    body = redone(before: "x = [1, 2]\n  n = 0", after: "x.fetch(\"a\")", write: "x = { \"a\" => 1 }")
    source = body.sub("if x.nil?", "if n == 0\n      n = 1")
    expect(reported(source)).to eq([])
  end

  it "reads parentheses around a marked local as the local" do
    # Ruby raises nothing.
    expect(reported(redone(after: "(x).upcase\n  \"a\" + ((x))"))).to eq([])
  end

  it "gives a block-local of the same name no mark" do
    # Ruby raises NoMethodError: the block's own `x` is `nil`.
    expect(reported(redone(after: "[1].each { |e; x| x.upcase }"))).to eq(["call.undefined-method"])
  end

  it "marks no instance variable of the caller for a block that runs on another object" do
    # Ruby raises NoMethodError: the block writes `String`'s `@w`.
    source = <<~RUBY
      class Foreign
        def m
          @w = nil
          n = 0
          String.class_eval do
            n += 1
            @w = 5
            redo if n < 2
          end
          @w.foo
        end
      end
      Foreign.new.m
    RUBY
    expect(reported(source)).to eq(["call.undefined-method"])
  end

  it "marks a name the body only changes in place" do
    # Ruby raises nothing: `g` stays below 9, so `z` is never written.
    source = <<~RUBY
      z = :a
      g = 0
      [1].each do
        g += 1
        z[0] = 5 if g > 9
        redo if g < 2
      end
    RUBY
    expect(reported(source)).to eq([])
  end

  it "changes no type" do
    # Ruby has "s" where the engine still reads `nil`.
    expect(diagnostics(redone(after: "assert_type(\"nil\", x)")).map(&:message).grep(/\Aassert_type /)).to eq([])
  end

  {
    "`call.undefined-method`" => ["z.upcase", "call.undefined-method"],
    "`call.argument-type-mismatch`" => ["\"a\" + z", "call.argument-type-mismatch"],
    "`flow.always-truthy-condition`" => ["puts 1 if z", "flow.always-truthy-condition"]
  }.each do |rule, (read, id)|
    it "still reports #{rule} on a local the body does not write" do
      # `z` stays `nil`.
      expect(reported(redone(before: "x = nil\n  z = nil", after: read))).to eq([id])
    end
  end

  it "still reports a possible `nil` receiver on a local the body does not write" do
    # Ruby raises NoMethodError for `m(false)`.
    source = <<~RUBY
      def m(flag)
        z = flag ? "s" : nil
        n = 0
        [1].each do
          if n == 0
            n = 1
            redo
          end
        end
        z.upcase
      end
      m(false)
    RUBY
    expect(reported(source)).to eq(["call.possible-nil-receiver"])
  end

  it "does not let a slot's mark withhold a call report" do
    # Ruby raises NoMethodError: `y` is 1.
    source = <<~RUBY
      def wr(h) = h[:k] = 1
      def m
        h = {}
        h[:k] ||= 0
        wr(h.itself)
        y = h[:k]
        puts 1 if y == 1
        y.upcase
      end
      m
    RUBY
    expect(reported(source)).to eq(["call.undefined-method"])
  end
end
