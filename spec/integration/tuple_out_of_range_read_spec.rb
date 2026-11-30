# frozen_string_literal: true

require "spec_helper"

# Issue #3333 — an out-of-range `[]` / `at` / `slice` with one literal Integer on a Tuple returns nil in Ruby. On a
# receiver vouched fresh (an Array literal, a call to a project method that returns only Array literals, or a local
# only ever written from those and only read as a read-only call's receiver) it answers the projection's answer (every
# element) plus `nil`; anywhere else it keeps the projection's nil-free answer. An in-range index keeps its precise
# element. A union of Tuples answers each member that way. `fetch` (which raises), the slice forms, `dig` and a Tuple
# the mutation census widened keep their answers. Each Ruby witness is in a comment beside the row.
RSpec.describe "out-of-range index read on a Tuple (#3333)", type: :runner do
  def dumped(source)
    analyze(source).diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  # One dump per line, and never of the tuple local itself: passing it to `dump_type` is a call the census reads
  # as one that may mutate it, which widens every later read.
  def types_of(prelude, *expressions)
    dumped("#{prelude}\n#{expressions.map { |e| "Rigor.dump_type(#{e})" }.join("\n")}\n")
  end

  let(:lone) { %(arr = [1, "two", :three]) }
  let(:union) { "def tup(flag) = flag ? [1, 2] : [3]\nt = tup(rand < 0.5)" }

  it "keeps the precise element for an in-range index" do
    # [1, "two", :three][1] => "two"; [..][-3] => 1
    expect(types_of(lone, "arr[1]", "arr[-3]", "arr.at(1)", "arr.slice(1)")).to eq(['"two"', "1", '"two"', '"two"'])
  end

  it "answers every element plus nil past either end of a lone tuple" do
    # [1, "two", :three][5] => nil; [..][-4] => nil; .at(5) => nil; .slice(5) => nil
    expect(types_of(lone, "arr[5]", "arr[-4]", "arr.at(5)", "arr.slice(5)"))
      .to eq(['"two" | 1 | :three | nil'] * 4)
  end

  it "answers the lone element plus nil past a one-element tuple's end" do
    # [3][1] => nil; [3][-2] => nil
    expect(types_of("x = [3]", "[3][1]", "x[1]", "x[-2]", "x.at(1)", "x.slice(1)")).to eq(["3?"] * 5)
  end

  it "answers each member of a union of tuples as a lone tuple" do
    # [1, 2][1] => 2, [3][1] => nil; [..][5] => nil; [1, 2][-2] => 1, [3][-2] => nil
    expect(types_of(union, "t[1]", "t[5]", "t[-2]", "t.at(1)", "t.slice(1)"))
      .to eq(["2 | 3 | nil", "1 | 2 | 3 | nil", "1 | 3 | nil", "2 | 3 | nil", "2 | 3 | nil"])
  end

  it "answers a fresh call's result directly" do
    # tup(true)[5] => nil; the argument folds the method to its `[1, 2]` arm
    expect(types_of("def tup(flag) = flag ? [1, 2] : [3]", "tup(true)[5]")).to eq(["1 | 2 | nil"])
  end

  it "keeps today's answer on a receiver not vouched fresh" do
    # A method that may return its argument, a parameter, a core call's result, a local written from either
    source = "def mix(flag, ints) = flag ? [1, 2] : ints\nm = mix(rand < 0.5, [rand(9)].map(&:succ))\n" \
             "def pick(xs) = xs[5]\nd = [3].dup\nc = [3].itself"
    expect(types_of(source, "m[5]", "m[0]", "pick([3])", "[3].dup[1]", "d[1]", "c[1]"))
      .to eq(["1 | 2 | Integer", "1 | Integer", "3", "3", "3", "3"])
  end

  it "(guard) keeps `fetch`, which raises out of range, deferring without nil" do
    expect(types_of(lone, "arr.fetch(5)")).to eq(['"two" | 1 | :three'])
    expect(types_of(union, "t.fetch(1)")).to eq(["2 | 3"])
  end

  it "(guard) keeps the slice forms, `first`, `last` and `dig` as they were" do
    expect(types_of(lone, "arr[1, 5]", "arr[4..]", "arr.first", "arr.last", "arr.dig(5)"))
      .to eq(['["two", :three]', "nil", "1", ":three", "nil"])
  end

  describe "possible-nil-receiver on the added nil" do
    def nil_receiver_lines(source)
      analyze(files: { "code.rb" => source }, config: { "severity_profile" => "strict" })
        .diagnostics.select { |d| d.rule.to_s == "call.possible-nil-receiver" }.map(&:line)
    end

    it "fires on an out-of-range read of a local tuple (the true positive)" do
      # x = [3]; x[1] => nil, so `v.succ` raises NoMethodError
      expect(nil_receiver_lines("x = [3]\nv = x[1]\nv.succ\n")).to eq([3])
    end

    it "fires on an out-of-range read of an Array literal (the true positive)" do
      expect(nil_receiver_lines("v = [3][1]\nv.succ\n")).to eq([2])
    end

    it "fires on an out-of-range read of a fresh call's result held in a local (the true positive)" do
      # tup(false)[1] => nil
      source = "def tup(flag) = flag ? [1, 2] : [3]\nt = tup(rand < 0.5)\nv = t[1]\nv.succ\n"
      expect(nil_receiver_lines(source)).to eq([4])
    end

    it "fires inside a method whose local is written fresh (the true positive)" do
      expect(nil_receiver_lines("class K\n  def go\n    x = [3]\n    v = x[1]\n    v.succ\n  end\nend\n")).to eq([5])
    end

    it "fires on a call to the class's own method that returns only Array literals (the true positive)" do
      source = "class K\n  def mk = [3]\n  def go\n    v = mk[1]\n    v.succ\n  end\nend\n"
      expect(nil_receiver_lines(source)).to eq([5])
    end

    # Only a receiverless or `self.` call is resolved to the def; another receiver's method is left unvouched, even
    # where it is the same def.
    it "(guard) does not fire on a call with another receiver" do
      source = "class K\n  def mk = [3]\n  def go\n    v = K.new.mk[1]\n    v.succ\n  end\nend\n"
      expect(nil_receiver_lines(source)).to eq([])
    end

    it "reads only the frame's own bindings, not a same-named local in a nested def (the true positive)" do
      source = "class C\n  def m = (x = $g)\nend\nx = [3]\nv = x[1]\nv.succ\n"
      expect(nil_receiver_lines(source)).to eq([6])
    end

    it "does not fire when another project method shares the name, which may answer the call instead" do
      source = "class K\n  def mk = [3]\n  def go\n    v = mk[1]\n    v.succ\n  end\nend\n" \
               "class L\n  def mk = @x\nend\n"
      expect(nil_receiver_lines(source)).to eq([])
    end

    # The fresh-call arm wants the project's only instance-side def of the name; these keep today's answer even where
    # Ruby would call the literal-returning def.
    it "(guard) does not fire when a class def and a top-level def share the name" do
      top = "def mk = [3]\nclass L\n  def mk = @x\nend\nv = mk[1]\nv.succ\n"
      in_class = "def mk = $g\nclass K\n  def mk = [3]\n  def go\n    v = mk[1]\n    v.succ\n  end\nend\n"
      expect([nil_receiver_lines(top), nil_receiver_lines(in_class)]).to eq([[], []])
    end

    it "does not fire on a method that may return something other than an Array literal" do
      source = "def r(f, xs)\n  return xs if f\n  [3]\nend\nv = r(rand < 0.5, [4])[1]\nv.succ\n"
      expect(nil_receiver_lines(source)).to eq([])
    end

    # Round 2 of #3455: each prints 3 under Ruby. The stale global or ivar Tuple reaches the read through a local copy,
    # a block parameter, an identity-like call or a boolean expression.
    it "does not fire on a stale Tuple reached through a copy, a block parameter or a call" do
      source = <<~RUBY
        $g = [1]
        class A
          attr_reader :t
          def initialize = @t = [1]
          def self.setup = $g << 2
          def c1; a = $g; v = a[1]; v.succ; end
          def c2; [$g].each { |a| v = a[1]; v.succ }; end
          def c3; v = $g.dup[1]; v.succ; end
          def c4; v = $g.itself[1]; v.succ; end
          def c5; v = $g.to_a[1]; v.succ; end
          def c6; v = (true && $g)[1]; v.succ; end
          def c7; a = $g || []; v = a[1]; v.succ; end
          def c8; a = @t; v = a[1]; v.succ; end
        end
        A.new.t << 2
      RUBY
      expect(nil_receiver_lines(source)).to eq([])
    end

    # A local whose object another holder or a `Method` may reach, which the census does not follow.
    it "does not fire on a local handed to a holder the census does not follow" do
      source = <<~RUBY
        class B
          def d1; a = [1]; a.method(:push).to_proc.(2); v = a[1]; v.succ; end
          def d2; a = [1]; [a.method(:push)][0].call(2); v = a[1]; v.succ; end
          def d3; a = [1]; Array.instance_method(:push).bind_call(*[a], 2); v = a[1]; v.succ; end
          def d4; a = [1]; b = a.each { }; b << 2; v = a[1]; v.succ; end
          def d5; a = [1]; h = { k: a }; h[:k] << 2; v = a[1]; v.succ; end
          def d6; a = [1]; a.tap { |x| x << 2 }; v = a[1]; v.succ; end
          def d7; a = [1]; [a].first << 2; v = a[1]; v.succ; end
        end
      RUBY
      expect(nil_receiver_lines(source)).to eq([])
    end

    # Each prints 3 under Ruby: the tuple grew where the census did not link the mutation to the read.
    it "does not fire through a global another method mutates" do
      source = <<~RUBY
        $g = [1]
        class A
          def self.setup = $g << 2
          def m5; v = $g[1]; v.succ; end
        end
      RUBY
      expect(nil_receiver_lines(source)).to eq([])
    end

    it "does not fire after `bind_call` hands the local to a mutator" do
      expect(nil_receiver_lines("a = [1]\nArray.instance_method(:push).bind_call(a, 2)\nv = a.at(1)\nv.succ\n"))
        .to eq([])
    end

    it "does not fire after `bind` hands the local to a mutator it then calls" do
      expect(nil_receiver_lines("a = [1]\nArray.instance_method(:push).bind(a).call(2)\nv = a[1]\nv.succ\n"))
        .to eq([])
    end

    it "does not fire after a mutator's Method object kept in a local runs" do
      expect(nil_receiver_lines("a = [1]\nm = a.method(:push)\nm.call(2)\nv = a[1]\nv.succ\n")).to eq([])
    end

    it "(guard) keeps the tuple after taking a non-mutator's Method object" do
      expect(types_of("a = [1]\nm = a.method(:size)\nm.call", "a")).to eq(["[1]"])
    end
  end

  it "(guard) leaves a tuple the mutation census widened alone" do
    # x = [3]; x << 4; x[1] => 4
    expect(types_of("x = [3]\nx << 4", "x[1]")).to eq(["3 | Dynamic[top] | Integer"])
  end
end
