# frozen_string_literal: true

require "spec_helper"

# Issue #4207 — the `nil` a `case` / `when` with no `else` answers over a subject of which only an untyped part is left
# past the last clause stays in the type and is no fuel for `call.possible-nil-receiver`
# (`Rigor::Inference::UnmatchedCase`). A `nil` with any other source still reports.
RSpec.describe Rigor::Inference::UnmatchedCase do
  def calls_in(node, found = [])
    found << node if node.is_a?(Prism::CallNode)
    node.compact_child_nodes.each { |child| calls_in(child, found) }
    found
  end

  def index(source)
    program = Prism.parse(source).value
    [program, Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)]
  end

  # Whether the nil-receiver rule reports the `v.upcase` that follows `body` in a method taking `o` and `c`.
  def reported?(body)
    program, scope_index = index("def t(o, c)\n#{body}\n  v.upcase\nend\n")
    sites = Rigor::Analysis::CheckRules::LexicalMethodSites.new(program)
    calls_in(program).any? do |call|
      facts = Rigor::Analysis::CheckRules::CallFacts.new(call, scope_index)
      call.name == :upcase && Rigor::Analysis::CheckRules::NilReceiver.diagnostic("mem.rb", call, facts, sites)
    end
  end

  def type_at_upcase(body)
    program, scope_index = index("def t(o, c)\n#{body}\n  v.upcase\nend\n")
    call = calls_in(program).find { |node| node.name == :upcase }
    scope_index[call].type_of(call.receiver).describe
  end

  describe "a nil only the unmatched path answers" do
    {
      "the value of a case over an untyped local" => 'v = case o when :a then "a" when :b then "b" end',
      "through parentheses" => 'v = (case o when :a then "a" end)',
      "a subject no guard narrows" => 'v = case o.kind when :a then "a" end',
      "a clause that ends a longer body" => %(v = case o when :a then puts(1)\n"a" end),
      "an untyped clause value beside a typed one" => 'v = case o when :a then "a" when :b then c end',
      "a nested case whose own miss is over an untyped subject" =>
        'v = case o when :a then case c when 1 then "a" end when :b then "b" end',
      "a local every clause assigns" => %(case o when :a then v = "a" when :b then v = "b" end),
      "a local that was nil before the case" => %(v = nil\ncase o when :a then v = "a" when :b then v = "b" end),
      "a local the one clause that goes on assigns" => %(case o when :a then v = "a" when :b then return 1 end),
      "Integer clauses that leave the untyped part of an Integer | untyped subject" =>
        %(n = c ? ARGV.size : o\nv = case n when ..0 then "a" when 1.. then "b" end),
      "an Integer literal between the ranges" =>
        %(n = c ? ARGV.size : o\nv = case n when ..0 then "a" when 1 then "b" when 2.. then "c" end),
      "a chain of elsif tests of one variable that assign" =>
        %(if o == :a then v = "a" elsif :b == o then v = "b" elsif (o.is_a?(String)) then v = "c" end),
      "the value of such a chain" => 'v = if o == :a || o == :b then "a" elsif String === o then "b" end',
      "a chain after a case whose value nobody takes" =>
        %(case o when :a then 1 end\nv = if c == 1 then "a" elsif c == 2 then "b" end),
      "a chain whose first test removes the listed member" =>
        %(n = c ? ENV.fetch("a") : o\nv = if n.is_a?(String) then "s" elsif n == :b then "b" end),
      "a chain whose last test removes the listed member" =>
        %(n = c ? nil : o\nv = if n == :b then "b" elsif n == :c then "c" elsif n.nil? then "n" end),
      "such a chain with an arm that exits" => %(if o == :a then return 1 elsif o == :b then v = "b" end),
      "such a chain over an instance variable" => 'v = if @o == :a then "a" elsif @o == :b then "b" end',
      "a class clause that leaves the untyped part" =>
        %(n = c ? ENV.fetch("a") : o\nv = case n when String then "a" end)
    }.each do |label, body|
      it "is not reported: #{label}" do
        expect(reported?(body)).to be(false)
      end
    end

    it "is not reported after any value or class test in a chain" do
      ["o == 1", "1 == o", "o.eql?(1)", "o.equal?(1)", "Integer === o", "o.is_a?(Integer)", "o.kind_of?(Integer)",
       "o.instance_of?(Integer)", "o.nil?"].each do |test|
        expect(reported?(%(v = if o == :a then "a" elsif #{test} then "b" end))).to be(false), test
      end
    end

    it "stays in the type" do
      expect(type_at_upcase('v = case o when :a then "a" end')).to eq('"a"?')
      expect(type_at_upcase('v = (case o when :a then "a" end) || 5')).to eq('"a" | 5')
    end
  end

  describe "a nil of the program's own" do
    {
      "a clause that answers nil" => 'v = case o when :a then "a" when :b then nil end',
      "an else that answers nil" => 'v = case o when :a then "a" else nil end',
      "an empty clause" => %(v = case o when :a then "a"\nwhen :b\nend),
      "a clause that assigns nothing" => %(case o when :a then v = "a" when :b then 1 end),
      "a clause that assigns nil" => %(case o when :a then v = "a" when :b then v = nil end),
      "a typed subject the clauses do not cover" => 'v = case ENV.fetch("a") when "a" then "b" end',
      "a listed member the clauses leave" => %(n = c ? ARGV.size : o\nv = case n when 1 then "a" when 2 then "b" end),
      "a listed String member no range tests" =>
        %(n = c ? "ab".chop : o\nv = case n when ..0 then "a" when 1.. then "b" end),
      "a parenthesised body whose last statement answers nil" => 'v = (case o when :a then "a" end; ENV["X"])',
      "a listed String member" => %(n = c ? "ab".chop : o\nv = case n when Integer then "a" end),
      "a lone if" => 'v = if o == :a then "a" end',
      "a lone if that assigns" => %(if o == :a then v = "a" end),
      "an elsif that tests another variable" => 'v = if o == :a then "a" elsif c == :b then "b" end',
      "an elsif that tests no one variable" => 'v = if o == :a then "a" elsif o == :b || c == 1 then "b" end',
      "an elsif that tests something else" => 'v = if o == :a then "a" elsif o.fine? then "b" end',
      "an elsif chain with an arm that answers nil" => 'v = if o == :a then nil elsif o == :b then "b" end',
      "an elsif chain whose last arm answers nil" => 'v = if o == :a then "a" elsif o == :b then nil end',
      "an elsif chain with an arm that assigns nothing" => %(if o == :a then v = "a" elsif o == :b then 1 end),
      "an elsif chain whose first arm assigns nothing" => %(if o == :a then 1 elsif o == :b then v = "a" end),
      "an elsif after an arm that tests another variable and exits" =>
        %(if c.fine? then return 1 elsif o == :b then v = "b" end),
      "an elsif after two such arms" =>
        %(if c.fine? then return 1 elsif c.ok? then raise "no" elsif o == :b then v = "b" end),
      "an elsif after a chain over another variable" =>
        %(if c == 1 then return 1 elsif c == 2 then return 2 elsif o == :b then v = "b" end),
      "an elsif chain with an arm that leaves a local an earlier pop marked" =>
        %(v = ARGV.dup.pop\nif o == :a then v = "a" elsif o == :b then puts "b" end),
      "an elsif that rebinds the variable it tests" =>
        %(n = ENV.fetch("a")\nv = if n == "a" then "a" elsif n == (n = o; 1) then "b" end),
      "an elsif after a decided predicate inside a chain's own arm" =>
        %(if o == :a then v = "a" elsif o == :b
if RUBY_VERSION < "2.0" then v = "x" elsif o == :z then v = "z" end
v.upcase
end
v = "a"),
      "an elsif after a decided predicate" => 'v = if RUBY_VERSION < "2.0" then "old" elsif o == :b then "b" end',
      "an elsif chain over a typed variable" =>
        %(n = ENV.fetch("a")\nv = if n == "a" then "a" elsif n == "b" then "b" end),
      "a nil from before a case whose every clause exits" =>
        %(v = c ? nil : "a"\ncase o when :a then return 1 end),
      "a nil written after the case" => %(v = case o when :a then "a" end\nv = nil if c),
      "a later write from another source" => %(v = case o when :a then "a" end\nv = ["a"].find { |q| q == o }),
      "a nested case over a typed subject" => 'v = case o when :a then case ARGV.size when 1 then "a" end end',
      "a clause that ends in nil after a nested case" =>
        %(v = case o when :a then case c when 1 then "a" end\nnil when :b then "b" end)
    }.each do |label, body|
      it "is reported: #{label}" do
        expect(reported?(body)).to be(true)
      end
    end

    # Each value holds a marked `case` before a `nil` of its own.
    {
      "an if arm beside one that exits" =>
        %(v = if c\ncase o when :a then 1 end\nENV["X"]\nelsif o.nil? then raise "a"\nelse raise "b" end),
      "the arm of a decided if" =>
        %(v = if RUBY_VERSION >= "3.0"\ncase o when :a then 1 end\nENV["X"]\nelsif o then "b" end),
      "an exhaustive case in a clause" =>
        %(n = ARGV.size\nv = case o when :a\ncase c when 1 then 1 end\n) +
          "case n when ..0 then nil when 1.. then 'z' end\nend",
      "a case over a typed subject in a clause" =>
        %(v = case o when :a\ncase c when 1 then 1 end\ncase ARGV.size when 0 then "z" end\nend),
      "an if chain in a clause" =>
        %(v = case o when :a\ncase c when 1 then 1 end\nif c == 1 then nil elsif c == 2 then "z" else "y" end\nend)
    }.each do |label, body|
      it "does not take the mark an earlier case left inside the value: #{label}" do
        reported = reported?(body)
        expect(reported).to be(true)
      end
    end

    it "does not take the mark an earlier case left" do
      expect(reported?(%(case o when :a then 1 end\nv = case c when :a then "a" else nil end))).to be(true)
      expect(reported?(<<~RUBY)).to be(true)
        case o when :a then 1 end
        v = if 1 == 1 then [nil, "a"].find { |q| q == o } elsif c then 2 end
      RUBY
      expect(reported?(<<~RUBY)).to be(true)
        case o when :a then 1 end
        n = c ? 1 : 2
        v = case n when 1 then nil when 2 then "z" end
      RUBY
    end
  end
end
