# frozen_string_literal: true

require "spec_helper"

# Issue #3333 — an out-of-range `[]` / `at` / `slice` with one literal Integer on a Tuple returns nil in Ruby. It
# answers the projection's answer (every element) plus `nil`; an in-range index keeps its precise element. A union
# of Tuples answers each member that way. `fetch` (which raises), the slice forms, `dig` and a Tuple the mutation
# census widened keep their answers. Each Ruby witness is in a comment beside the row.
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

  it "keeps a non-tuple member's own answer beside a tuple member's" do
    # [1, 2][5] => nil, an Array[Integer] reads Integer (the projection's nil-free answer)
    source = "def mix(flag, ints) = flag ? [1, 2] : ints\nm = mix(rand < 0.5, [rand(9)].map(&:succ))"
    expect(types_of(source, "m[5]", "m[0]")).to eq(["1 | 2 | Integer | nil", "1 | Integer"])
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
