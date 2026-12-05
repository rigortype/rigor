# frozen_string_literal: true

require "spec_helper"

# Issue #1801 — a splat stands for any number of positional arguments, so overload selection does not rule an overload
# out by arity alone. Counted as one positional, `ph(*xs, a: "s")` skipped the one-parameter `(Hash[Symbol, String])`
# overload, which takes `{ a: "s" }` when `xs` is empty (`def ph2(h) = h; ph2(*[], a: "s")` is `{ a: "s" }`), and took
# the keyword overload through the first-overload fallback.
RSpec.describe "Overload selection behind a splat argument (#1801)", type: :runner do
  let(:sig) do
    { "s.rbs" => <<~RBS }
      class S
        def ph: (a: Integer) -> Integer
              | (Hash[Symbol, String]) -> String
        def two: (Integer, Integer) -> Integer
               | (String) -> String
        def none: () -> Integer
                | (String, String, String) -> String
        def tail: (*Integer, String) -> String
                | (Symbol) -> Symbol
        def each_two: (Integer) { (Integer) -> void } -> void
                    | (Integer, Integer) { (String) -> void } -> void
        def each_same: (Integer) { (Integer) -> void } -> void
                     | (Integer, Integer) { (Integer) -> void } -> void
        def opts: () -> Hash[Symbol, untyped]
        def list: () -> Array[untyped]
        def pair: () -> [Integer, Integer]
        def stale: (Integer, Integer) -> Integer
                 | (Integer) -> String
                 | (Integer, Integer, Integer) -> Symbol
        def rest3: (Integer, Integer, Integer, *Integer) -> Integer
                 | (String) -> String
        def kw: (Integer, Integer, a: Integer) -> Integer
              | (Integer, Integer, Hash[Symbol, Integer]) -> String
        def mix: (String, String, Integer) -> String
               | (String, Integer) -> Integer
      end
    RBS
  end

  def dumped_types(source)
    prelude = %(require "rigor/testing"\ninclude Rigor::Testing\ns = S.new\nxs = s.list\n)
    result = analyze(prelude + source, sig: sig)
    result.diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  it "reports nothing on a splat call the positional Hash overload takes" do
    result = analyze(<<~RUBY, sig: sig)
      xs = S.new.list
      S.new.ph(*xs, a: "s").upcase
      S.new.ph(*xs, { a: "s" }).upcase
    RUBY
    expect(result.diagnostics.select(&:error?).map(&:message)).to eq([])
  end

  it "reaches the overload a splat of no arguments leaves the keyword hash to" do
    expect(dumped_types(<<~RUBY)).to eq(%w[Integer String String Integer])
      dump_type(s.ph(a: 1))
      dump_type(s.ph(*xs, a: "s"))
      dump_type(s.ph(*xs, { a: "s" }))
      dump_type(s.ph(*xs, a: 1))
    RUBY
  end

  # A double splat's keys are unknown, so neither overload is proven and the returns join.
  it "joins the overloads a double splat behind a splat may reach" do
    expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Integer | String]"])
      dump_type(s.ph(*xs, **s.opts, a: "s"))
    RUBY
  end

  it "joins every overload some count of the splat's elements reaches" do
    expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Integer | String]", "Dynamic[Integer | String]"])
      dump_type(s.two(*xs))
      dump_type(s.none(*xs))
    RUBY
  end

  # The arguments beside the splat still rule overloads out, wherever the splat's count puts them.
  it "keeps ruling out the overloads the other arguments do not fit" do
    expect(dumped_types(<<~RUBY)).to eq(%w[Integer String String Symbol])
      dump_type(s.two(1, *xs))
      dump_type(s.two("x", *xs))
      dump_type(s.tail(*xs, "x"))
      dump_type(s.tail(*xs, :x))
    RUBY
  end

  # Three splats against `rest3` pass the cap on spelled-out counts; the other arguments must still fit a parameter.
  it "keeps type-checking the other arguments past the cap on spelled-out counts" do
    expect(dumped_types(<<~RUBY)).to eq(%w[String Integer])
      dump_type(s.rest3("s", *xs, *xs, *xs))
      dump_type(s.rest3(1, *xs, *xs, *xs))
    RUBY
  end

  # A block parameter has one type per binding, so it binds only where every overload the splat may reach agrees.
  it "binds block parameters only where the overloads a splat may reach agree" do
    expect(dumped_types(<<~RUBY)).to eq(%w[Dynamic[top] Integer Integer])
      s.each_two(*xs) { |v| dump_type(v) }
      s.each_same(*xs) { |v| dump_type(v) }
      s.each_two(1) { |v| dump_type(v) }
    RUBY
  end

  # Issue #1813 — a splat of an array literal, whose arity is syntactic, is the positional call it spells out, so it
  # selects as that call does. CRuby: `def two(*a) = a; two(*[1, 2])` is `[1, 2]`.
  it "selects the overload a splat of an array literal spells out" do
    expect(dumped_types(<<~RUBY)).to eq(%w[Integer String Integer Integer Integer])
      dump_type(s.two(*[1, 2]))
      dump_type(s.two(*["a"]))
      dump_type(s.two(*([1, 2])))
      dump_type(s.two(1, *[2]))
      dump_type(s.mix(*["a"], 1))
    RUBY
  end

  # An `Array[E]` of unknown length and an anonymous `*` keep the count open. So does any operand but an array
  # literal, whatever it types as: a local's tuple (`ts`), a union of tuples, and a call, which is not typed inside the
  # dispatch.
  it "keeps the join for a splat whose length is unknown" do
    expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Integer | String]"] * 5)
      dump_type(s.two(*xs))
      ts = [1, 2]
      dump_type(s.two(*ts))
      us = s.list.empty? ? [1, 2] : ["a"]
      dump_type(s.two(*us))
      def fwd(*) = dump_type(S.new.two(*))
      dump_type(s.two(*s.pair))
    RUBY
  end

  # A local's tuple may be a stale fold the engine cannot see: a lambda made before the assignment mutates or rebinds
  # it (#1282), or an alias held in a collection element shrinks it (#601). Each call below passes one argument, so
  # CRuby takes the `(Integer) -> String` overload and every line runs; read through the stale `[1, 2]`, the call
  # took `(Integer, Integer) -> Integer` and reported `upcase` undefined on Integer. The literal control still selects.
  it "reports nothing where a local's tuple is stale" do
    result = analyze(<<~RUBY, sig: sig)
      s = S.new
      xs = nil; pr = -> { xs.pop }; xs = [1, 2]; pr.call; s.stale(*xs).upcase
      xs = nil; pr = -> { xs = [1] }; xs = [1, 2]; pr.call; s.stale(*xs).upcase
      q = [[1, 2]]; xs = q.first; q.each(&:pop); s.stale(*xs).upcase
      q = { a: [1, 2] }; xs = q.fetch(:a); q.values.each(&:pop); s.stale(*xs).upcase
      s.stale(*[1]).upcase
    RUBY
    # The lambda's `xs.pop` is read on the `nil` it was made over, a separate finding (#1282), so only the calls this
    # selection answers are asserted.
    expect(result.diagnostics.select(&:error?).map(&:message).grep(/upcase/)).to eq([])
    expect(dumped_types("dump_type(s.stale(*[1, 2]))")).to eq(%w[Integer])
  end

  # The keyword hash after a spelled-out splat is still the call's keywords. CRuby: `def kw(x, y, h = nil, a: nil) =
  # [h, a]; kw(*[1, 2], a: 3)` is `[nil, 3]`.
  it "keeps reading the keyword hash after a spelled-out splat as keywords" do
    expect(dumped_types(<<~RUBY)).to eq(%w[Integer String])
      dump_type(s.kw(*[1, 2], a: 3))
      dump_type(s.kw(*[1, 2], { a: 3 }))
    RUBY
  end

  # A splatted array's last element is passed as keywords when it is a `ruby2_keywords` hash, so a tuple holding a
  # value that may be a Hash is not spelled out (#3157's rule).
  it "keeps a tuple holding a possible Hash open" do
    expect(dumped_types(<<~RUBY)).to eq(["Dynamic[Integer | String]"])
      dump_type(s.two(*[{ a: 1 }]))
    RUBY
  end

  it "binds block parameters from the overload a splat of a known tuple selects" do
    expect(dumped_types(<<~RUBY)).to eq(%w[String Integer String])
      s.each_two(*[1, 2]) { |v| dump_type(v) }
      s.each_two(*[1]) { |v| dump_type(v) }
      s.each_two(*[1], 2) { |v| dump_type(v) }
    RUBY
  end
end
