# frozen_string_literal: true

require "spec_helper"

# Issue #4226 — a block call that mutates an index or a memo kept the receiver's elements from reading as their
# literals: `@ops.each_with_object([]) { |op, acc| acc << op }` turned `Array[:add | :sub]` into `Array[Symbol]`, and
# the next block's lookup keyed by the element reported `call.possible-nil-receiver` on correct code. The receiver
# widens only when the mutation can reach it or one of its elements. A "still widens" example pins a program whose
# element or receiver Ruby does change, unless its comment says it is conservative.
RSpec.describe "receiver widening by a block's parameters", type: :runner do
  def diagnostics(source, sig: {})
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig).diagnostics
  end

  def dumped_types(source, sig: {})
    diagnostics(source, sig: sig).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  # `body` run in a method after `@ops` is built from the arguments, then `dump_type(@ops)`.
  def ops_after(body)
    dumped_types(<<~RUBY)
      class P
        def initialize
          @ops = ARGV.map { |s| s == "+" ? :add : :sub }
        end

        def current = @ops

        def run
          #{body}
          dump_type(@ops)
        end
      end
    RUBY
  end

  def ops_as_local_after(body)
    dumped_types(<<~RUBY)
      ops = ARGV.map { |s| s == "+" ? :add : :sub }
      #{body}
      dump_type(ops)
    RUBY
  end

  let(:precise) { ["Array[:add | :sub]"] }
  let(:widened_ops) { ["Array[Symbol]"] }

  it "stays silent on the lookup the issue reported" do
    rules = diagnostics(<<~RUBY).map(&:rule)
      class P3
        BOTH = { add: "plus", sub: "minus" }.freeze
        def initialize
          @ops = ARGV.map { |s| s == "+" ? :add : :sub }
        end

        def run
          @ops.each_with_object([]) { |op, acc| l = BOTH[op]; acc << l.upcase }
          @ops.reverse_each { |op| l = BOTH[op]; l.upcase }
        end
      end
    RUBY
    expect(rules).not_to include("call.possible-nil-receiver")
  end

  {
    "a literal memo" => "@ops.each_with_object([]) { |op, acc| acc << op }",
    "a memo pushed into" => "@ops.each_with_object([]) { |op, acc| acc.push(op) }",
    "an inject memo" => "@ops.inject([]) { |acc, op| acc << op }",
    "an inject memo stored into behind a condition" => "@ops.inject([]) { |acc, op| acc << op if acc.size < 3 }",
    "an index" => "@ops.each_with_index { |op, i| i.to_s << \"x\" }",
    "an enumerator index" => "@ops.each.with_index { |op, i| i.to_s << \"x\" }",
    "a local memo" => "out = []; @ops.each_with_object(out) { |op, acc| acc << op }",
    "a local memo read after the call" => "out = []; @ops.each_with_object(out) { |op, acc| acc << op }; out",
    "a new Set" => "@ops.each_with_object(Set.new) { |op, acc| acc << op }",
    "an unfrozen String literal" => "@ops.each_with_object(+\"\") { |op, acc| acc << op.to_s }",
    "a grouping Hash" => "@ops.each_with_object(Hash.new { |h, k| h[k] = [] }) { |op, h| h[op] << op }"
  }.each do |label, body|
    it "keeps the elements under a mutation of #{label}" do
      expect(ops_after(body)).to eq(precise)
    end
  end

  it "keeps a local receiver's elements under a memo and an index" do
    expect(ops_as_local_after("ops.each_with_object([]) { |op, acc| acc << op }")).to eq(precise)
    expect(ops_as_local_after("ops.inject([]) { |acc, op| acc << op }")).to eq(precise)
    expect(ops_as_local_after("ops.each_with_index { |op, i| i.to_s << \"x\" }")).to eq(precise)
  end

  {
    "the memo argument is the receiver" =>
      "@ops.each_with_object(@ops) { |op, acc| acc << :x if acc.size < 4 }",
    "the memo literal holds the receiver" =>
      "@ops.each_with_object([@ops]) { |op, acc| acc.first << :x if acc.first.size < 3 }",
    "the block stores the receiver into the memo" =>
      "@ops.each_with_object([]) { |op, acc| acc << @ops; acc.last << :x }",
    "the block stores an alias of the receiver into the memo" =>
      "a = @ops; @ops.each_with_object([]) { |op, acc| acc << a; acc.last << :x if acc.last.size < 4 }",
    "an inject block answers another object" =>
      "@ops.inject([]) { |acc, op| acc << :x if acc.size < 9; current }",
    "an inject block passes another object to next" =>
      "@ops.inject([]) { |acc, op| next current if op == :add; acc << :x if acc.size < 9; acc }",
    # Conservative: `@keep` holds `out`, and nothing here mutates it.
    "a local memo was handed to another holder" =>
      "out = []; @keep = out; @ops.each_with_object(out) { |op, acc| acc << op }",
    "a local memo is bound to another object too" =>
      "out = []; out = current; @ops.each_with_object(out) { |op, acc| acc << :x if acc.size < 4 }",
    "a local memo may be written by eval" =>
      "out = []; eval(\"out = @ops\"); @ops.each_with_object(out) { |op, acc| acc << :x if acc.size < 4 }"
  }.each do |label, body|
    it "still widens when #{label}" do
      expect(ops_after(body)).to eq(widened_ops)
    end
  end

  it "still widens when a memo parameter default may hold the receiver" do
    expect(dumped_types(<<~RUBY)).to eq(widened_ops)
      class P
        def initialize
          @ops = ARGV.map { |s| s == "+" ? :add : :sub }
        end

        def run(flag, out = @ops)
          out = [] if flag
          @ops.each_with_object(out) { |op, acc| acc << :x if acc.size < 4 }
          dump_type(@ops)
        end
      end
    RUBY
  end

  it "still widens a local memo that is the receiver" do
    expect(dumped_types("xs = [1, 2]\nxs.each_with_object(xs) { |x, acc| acc << 3 if acc.size < 4 }\ndump_type(xs)\n"))
      .to eq(["Array[Integer]"])
  end

  # Conservative: a later pass of the loop reads `out` again after it was handed to `@keep`.
  it "widens when a loop can run the call again after a local memo was handed on" do
    expect(dumped_types(<<~RUBY)).to eq(["Array[Integer] | [1, 2]"])
      xs = [1, 2]
      out = []
      i = 0
      while i < 2
        xs.each_with_object(out) { |x, acc| acc << 3 if acc.size < 4 }
        @keep = out
        i += 1
      end
      dump_type(xs)
    RUBY
  end

  {
    "an element is mutated through its parameter" =>
      ["xs = [[\"a\"]]; xs.each_with_object([]) { |x, acc| x << \"y\" }", "Array[Array[String]]"],
    "a literal String element is mutated through its parameter" =>
      ["xs = [\"a\"]; xs.each_with_object([]) { |s, acc| s << \"b\" }", "Array[String]"],
    "a mutable element read back from the memo is mutated" =>
      ["xs = [[1]]; xs.each_with_object([]) { |x, acc| acc << x; acc.last << 1 }", "Array[Array[Integer]]"],
    "a mutable element stored in the memo is mutated after the call" =>
      ["xs = [[\"a\"]]; r = xs.each_with_object([]) { |x, acc| acc << x }; r.first << \"b\"",
       "Array[Array[String]]"],
    "an index parameter is rebound to an element" =>
      ["xs = [\"a\"]; xs.each_with_index { |x, i| i = x; i << \"b\" }", "Array[String]"]
  }.each do |label, (body, widened)|
    it "still widens the outer collection when #{label}" do
      expect(dumped_types("#{body}\ndump_type(xs)\n")).to eq([widened])
    end
  end

  # Guard: the mutation is on the receiver itself, which the straight-line widening handles.
  it "still widens a receiver the block mutates by name" do
    expect(dumped_types("xs = [1, 2]\nxs.each_with_index { |x, i| xs << x if xs.size < 4 }\ndump_type(xs)\n"))
      .to eq(["Array[1 | 2]"])
  end

  it "still widens under a non-core each_with_index that yields elements in the second slot" do
    sig = { "pairs.rbs" => <<~RBS }
      class Pairs[E]
        def self.build: () -> Pairs[[String]]
        def each_with_index: () { (E, E) -> void } -> self
      end
    RBS
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(["Pairs[Array[String]]"])
      pairs = Pairs.build
      pairs.each_with_index { |a, b| b << "x" }
      dump_type(pairs)
    RUBY
  end
end
