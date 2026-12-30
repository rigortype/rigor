# frozen_string_literal: true

require "spec_helper"

# Issue #4226 — a block that mutates its memo, its index or a value of its own erases the literals of its receiver's
# elements: `ops` reads `Array[Symbol]` where it was `Array[:add | :sub]`. The type stays erased. A `nil` that a later
# lookup keyed by an element has only because of that is not reported, and any other one is.
RSpec.describe "a `nil` that erased element literals alone bring in is not reported (#4226)", type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def possible_nils(source)
    diagnostics(source).map(&:rule).count("call.possible-nil-receiver")
  end

  def dumped_types(source)
    diagnostics(source).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  # `ERASE` and `LOOKUP` in a body stand for the block that erases the literals, and for a later lookup by element.
  def expand(body)
    body.gsub("ERASE", "ops.each_with_object([]) { |op, acc| acc << op }")
        .gsub("LOOKUP", "ops.each { |op| l = BOTH[op]; l.upcase }")
  end

  # `body` in a method that has the literal elements in the local `ops`.
  def with_local(body, ops: 'ARGV.map { |s| s == "+" ? :add : :sub }', prelude: "")
    <<~RUBY
      BOTH = { add: "plus", sub: "minus" }.freeze
      HALF = { add: "plus" }.freeze
      #{prelude}
      def run
        ops = #{ops}
        #{expand(body)}
      end
      run
    RUBY
  end

  # `body` in a method of a class whose constructor writes `@ops`.
  def with_ivar(body, methods: "")
    <<~RUBY
      class P
        BOTH = { add: "plus", sub: "minus" }.freeze
        HALF = { add: "plus" }.freeze
        def initialize
          @ops = ARGV.map { |s| s == "+" ? :add : :sub }
        end

        #{methods}
        def run
          #{expand(body).gsub(/(?<!@)\bops\b/, '@ops')}
        end
      end
    RUBY
  end

  it "reports nothing on the issue's program" do
    body = <<~RUBY
      @ops.each_with_object([]) { |op, acc| l = BOTH[op]; acc << l.upcase }
      @ops.reverse_each { |op| l = BOTH[op]; l.upcase }
    RUBY
    expect(possible_nils(with_ivar(body))).to eq(0)
  end

  {
    "a memo" => "ERASE",
    "a memo held by a local" => "out = []; ops.each_with_object(out) { |op, acc| acc << op }",
    "a memo's slot" => "ops.each_with_object({}) { |op, h| (h[op] ||= []) << 1 }",
    "an inject memo" => "ops.inject([]) { |acc, op| acc << op }",
    "an index's String" => "ops.each_with_index { |op, i| i.to_s << \"x\" }",
    "an element's String" => "ops.reverse_each { |op| op.to_s.dup << \"x\" }"
  }.each do |label, mutation|
    it "keeps the erased type and reports nothing after a mutation of #{label}" do
      expect(dumped_types(with_local("#{mutation}; dump_type(ops)"))).to eq(["Array[Symbol]"])
      expect(possible_nils(with_local("#{mutation}; LOOKUP"))).to eq(0)
      expect(possible_nils(with_ivar("#{mutation}; LOOKUP"))).to eq(0)
    end
  end

  it "keeps the type of the lookup" do
    body = "ERASE; ops.each { |op| dump_type(op); dump_type(BOTH[op]) }"
    expect(dumped_types(with_local(body))).to eq(["Symbol", '"minus" | "plus" | nil'])
  end

  {
    "through `it`" => "ops.each { l = BOTH[it]; l.upcase }",
    "through copies" => "b = ops; b.each { |op| k = op; l = BOTH[k]; m = l; m.upcase }",
    "in a memo block" => "ops.each_with_object([]) { |op, acc| l = BOTH[op]; acc << l.upcase }",
    "in a nested block" => "1.times { ops.each { |op| l = BOTH[op]; l.upcase } }",
    "after a second erasing block" => "ERASE; LOOKUP",
    "past a branch that writes another value" => "ops.each { |op| l = op ? BOTH[op] : \"x\"; l.upcase }",
    "past a branch that writes a value of its own" => "ops.each { |op| l = BOTH[op]; l = \"x\" if ARGV.any?; l.upcase }"
  }.each do |label, body|
    it "reports nothing on a lookup #{label}" do
      expect(possible_nils(with_local("ERASE; #{body}"))).to eq(0)
    end
  end

  it "reports nothing where one branch alone erased the literals" do
    expect(possible_nils(with_local("ERASE if ARGV.any?; b = ops; l = BOTH[b.first || :add]; l.upcase"))).to eq(0)
  end

  it "reports nothing past a call that writes the instance variable, and past a second erasing block after it" do
    ["ERASE; reset; LOOKUP", "ERASE; reset; ERASE; LOOKUP"].each do |body|
      expect(possible_nils(with_ivar(body, methods: "def reset = @ops = [:sub, :add]"))).to eq(0)
    end
  end

  it "reports nothing on String elements that only the memo is mutated beside" do
    body = "ERASE; ops.each { |op| l = { \"a\" => \"x\", \"b\" => \"y\" }[op]; l.upcase }"
    expect(possible_nils(with_local(body, ops: 'ARGV.map { |s| s == "+" ? "a" : "b" }'))).to eq(0)
  end

  # Ruby raises on each of these, or may.
  {
    "a key the Hash lacks for one element" => "ops.each { |op| l = HALF[op]; l.upcase }",
    "a literal key the Hash lacks" => "ops.each { |op| l = ARGV.any? ? BOTH[op] : BOTH[:mul]; l.upcase }",
    "a key from an open source" => "k = $stdin.gets.to_sym; l = BOTH[k]; l.upcase",
    "a parameter rebound to an open key" => "ops.each { |op| op = $stdin.gets.to_sym; l = BOTH[op]; l.upcase }",
    "an element pushed later" => "ops << :mul; LOOKUP",
    "an element pushed later in a block" => "1.times { ops << :mul }; LOOKUP",
    "an element stored later" => "ops[0] = :mul; LOOKUP",
    "a `nil` a branch writes" => "ops.each { |op| l = BOTH[op]; l = nil if ARGV.any?; l.upcase }",
    "a `nil` written inside the value" =>
      "ops.each { |op| l = (x = BOTH[op]; x = nil if ARGV.any?; x); l.upcase }",
    "a `nil` a block writes" => "ops.each { |op| l = BOTH[op]; 1.times { l = nil if ARGV.any? }; l.upcase }"
  }.each do |label, body|
    it "still reports #{label}" do
      expect(possible_nils(with_local("ERASE; #{body}"))).to eq(1)
    end
  end

  it "still reports where the block pushes to the receiver itself" do
    body = "ops.each_with_object([]) { |op, acc| acc << op; ops << $stdin.gets.to_sym if ops.size < 3 }; LOOKUP"
    expect(possible_nils(with_local(body))).to eq(1)
  end

  it "still reports where the memo is the receiver" do
    body = "ops.each_with_object(ops) { |op, acc| acc << :mul if acc.size < 3 }; LOOKUP"
    expect(possible_nils(with_local(body))).to eq(1)
  end

  it "still reports where the instance variable is rebound to open keys" do
    body = "@ops = ARGV.map { |s| s == \"+\" ? :add : :sub }; ERASE; @ops = [$stdin.gets.to_sym]; LOOKUP"
    expect(possible_nils(with_ivar(body))).to eq(1)
  end

  # Guard: the marks a `retry` carries are dropped by the rebinds before it too.
  it "still reports on a pass a `retry` starts from a value that was open before the literals" do
    body = <<~RUBY
      begin
        LOOKUP
        ops = ARGV.map { |s| s == "+" ? :add : :sub }
        ERASE
        raise ArgumentError if ARGV.size > 5
      rescue ArgumentError
        retry
      end
    RUBY
    expect(possible_nils(with_local(body, ops: "ARGV.map(&:to_sym)"))).to eq(1)
  end

  it "still reports where the elements were open before the block" do
    expect(possible_nils(with_local("ERASE; LOOKUP", ops: "ARGV.map(&:to_sym)"))).to eq(1)
  end

  it "still reports where a String element is mutated in place, in the same block or a later one" do
    use = "ops.each { |op| l = { \"a\" => \"x\", \"b\" => \"y\" }[op]; l.upcase }"
    ops = 'ARGV.map { |s| s == "+" ? +"a" : +"b" }'
    ["ops.each_with_object([]) { |op, acc| op << \"x\" }", "ERASE; ops.each { |op| op << \"x\" }"].each do |mutation|
      expect(possible_nils(with_local("#{mutation}; #{use}", ops: ops))).to eq(1)
    end
  end
end
