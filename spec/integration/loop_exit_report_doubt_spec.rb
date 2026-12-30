# frozen_string_literal: true

require "spec_helper"

# Issue #4032 — a lookup stored in a loop body loses its ADR-101 optimistic mark at the loop's edges, so a condition
# on the value reads the lookup's nil-free type as proof. The loop gives such a name the report doubt instead: the
# condition is no longer reported, and types and marks stay as they were (#4032 stays open for the type).
#
# The Ruby witness is what CRuby 4.0.10 reaches when every lookup misses (`Src#mixed` answers `{}`) and `Src#flag`
# answers true as often as the program needs.
module LoopReportDoubtPrograms
  SIG = <<~RBS
    class Src
      def initialize: (?Integer n) -> void
      def mixed: () -> Hash[Symbol, Integer | String]
      def h: () -> Hash[Symbol, Integer]
      def flag: () -> bool
      def int: () -> Integer
    end
  RBS

  # Each loop, followed by a condition on the value it leaves. Ruby: each returns `:miss`.
  LOOPS = {
    "a `while v.is_a?(String)` loop" => "v = s.mixed[k]\nwhile v.is_a?(String)\n  v = s.mixed[:x]\nend\n",
    "a `while` loop" => "v = s.mixed[k]\nwhile s.flag\n  v = s.mixed[:x]\nend\n",
    "an `until` loop" => "v = s.mixed[k]\nuntil !s.flag\n  v = s.mixed[:x]\nend\n",
    "a `begin … end while` loop" => "v = s.mixed[k]\nbegin\n  v = s.mixed[:x]\nend while s.flag\n",
    "a `next` exit" => "v = 1\nwhile s.flag\n  v = s.mixed[:x]\n  next\nend\n",
    "a `break` exit" => "v = 1\nwhile s.flag\n  if s.flag\n    v = s.mixed[:x]\n    break\n  end\nend\n",
    "an endless loop" => "v = 1\nwhile true\n  v = s.mixed[:x]\n  break\nend\n",
    "a local the body binds first" => "while s.flag\n  v = s.mixed[:x]\nend\n",
    "a copy made in a later iteration" => "v = 1\nw = 2\nwhile s.flag\n  w = v\n  v = s.mixed[:x]\nend\nv = w\n",
    "an instance variable" => "@v = s.mixed[k]\nwhile s.flag\n  @v = s.mixed[:x]\nend\nv = @v\n",
    "a lookup stored before a loop that rewrites it" => "v = s.mixed[k]\nwhile k == :never\n  v = s.int\nend\n",
    "a value stored before the loop ends" => "v = 1\nwhile s.flag\n  v = s.mixed[:x]\nend\n"
  }.freeze

  CONDITIONS = <<~RUBY
    x = v ? :hit : :miss
    if x == :miss
      :miss
    end
    y = v && :hit
    z = y ? :hit : :miss
    @x = v ? :hit : :miss
    @x == :miss ? z : :hit
  RUBY

  # The loops that report `call.possible-nil-receiver` if the mark itself is carried past them; each reads as it did
  # before the doubt, with no report. TAIL is `x = v ? v.succ : nil; x.succ`. Ruby runs each.
  TAIL = "x = v ? v.succ : nil\nx.succ\n"
  CONTROLS = {
    "an `|| 0` default (Ruby: 2)" => <<~RUBY + TAIL,
      v = s.int
      while s.flag
        v = s.h[:zzz] || 0
      end
    RUBY
    "a `next unless v` guard (Ruby: 4)" => <<~RUBY + TAIL,
      v = s.int
      while s.flag
        v = s.h[:a]
        next unless v
        v = v.succ
      end
    RUBY
    "a `while` body that always rewrites (Ruby: 9)" => <<~RUBY + TAIL,
      v = s.h[:zzz]
      i = 0
      while i < 3
        v = s.int
        i += 1
      end
    RUBY
    "an `until` body that always rewrites (Ruby: 9)" => <<~RUBY + TAIL,
      v = s.h[:zzz]
      done = false
      until done
        v = s.int
        done = !s.flag
      end
    RUBY
    "a plain read (Ruby: 3)" => <<~RUBY + TAIL,
      v = s.int
      while s.flag
        v = s.h[:a]
      end
    RUBY
    "a condition that tests the stored value (Ruby: 8)" => <<~RUBY,
      v = s.int
      more = true
      r = 0
      while more
        x = v ? v.succ : nil
        r += x.succ
        v = s.h[:zzz]
        more = !v.nil?
      end
      r
    RUBY
    "an index walk (Ruby: 11)" => <<~RUBY
      items = [3, 4].map { |n| n }
      i = 0
      v = items[0]
      r = 0
      while i < items.size
        x = v ? v.succ : nil
        r += x.succ
        i += 1
        v = items[i]
      end
      r
    RUBY
  }.freeze
end

RSpec.describe "an optimistic mark a loop drops becomes a report doubt" do
  include RunnerHelpers

  def program(body) = "class Probe\n  def m(k)\n    s = Src.new(3)\n#{body.gsub(/^/, '    ')}  end\nend\n"

  def findings(body)
    result = analyze(program(body), sig: { "src.rbs" => LoopReportDoubtPrograms::SIG })
    result.diagnostics.reject { |d| d.rule == "flow.dead-assignment" }.map(&:rule)
  end

  def always_truthy = ["flow.always-truthy-condition"]

  LoopReportDoubtPrograms::LOOPS.each do |name, loop_body|
    it "reports no condition on the value past #{name}" do
      expect(findings("#{loop_body}#{LoopReportDoubtPrograms::CONDITIONS}")).to eq([])
    end
  end

  LoopReportDoubtPrograms::CONTROLS.each do |name, body|
    it "adds no report past #{name}" do
      expect(findings(body)).to eq([])
    end
  end

  # Ruby: `:hit`, so each report below is true of its program.
  let(:test_of_a) { "x = v ? :a : :b\nif x == :b\n  :b\nend\n" }

  it "still reports past a loop that holds no mark" do
    expect(findings("v = s.int\nwhile s.flag\n  v = s.int\nend\n#{test_of_a}")).to eq(always_truthy)
  end

  # The mark from before the loop does not reach past an endless one, and the plain write clears the doubt in the body.
  it "still reports once a plain write after the loop replaces the value" do
    body = "v = s.mixed[k]\nwhile s.flag\n  v = s.mixed[:x]\nend\nv = s.int\n#{test_of_a}"

    expect(findings(body)).to eq(always_truthy)
  end

  it "still reports past an endless loop that rewrites a marked local" do
    body = "v = s.mixed[k]\nwhile true\n  v = 1\n  break\nend\n#{test_of_a}"

    # `v ? …` on the constant `1`, and `x == :b`.
    expect(findings(body)).to eq(always_truthy * 2)
  end

  it "still reports past an endless loop whose fall-through alone holds the mark" do
    body = "v = 1\nwhile true\n  if s.flag\n    v = 1\n    break\n  end\n  v = s.mixed[:x]\nend\n#{test_of_a}"

    expect(findings(body)).to eq(always_truthy * 2)
  end

  it "still reports past a `begin … end while` body that rewrites a marked local" do
    expect(findings("v = s.mixed[k]\nbegin\n  v = 1\nend while s.flag\n#{test_of_a}")).to eq(always_truthy)
  end

  # The instance variable keeps its mark, and the guard drops it, as they did before: no doubt stands beside it.
  it "still reports on an instance variable past a guard that drops the mark it kept" do
    body = "@v = s.mixed[k]\nwhile s.flag\n  @v = s.mixed[:x]\nend\nreturn unless @v\nv = @v\n#{test_of_a}"

    expect(findings(body)).to eq(always_truthy)
  end

  it "reports no condition on a value only a `break` arm stores" do
    body = "v = 1\nwhile s.flag\n  if s.flag\n    v = s.mixed[:x]\n    break\n  end\n  v = 2\nend\n" \
           "#{LoopReportDoubtPrograms::CONDITIONS}"

    expect(findings(body)).to eq([])
  end

  # Ruby: 2, through the `else`.
  it "reports no `else` as unreachable on the value" do
    body = "v = s.mixed[k]\nwhile s.flag\n  v = s.mixed[:x]\nend\ncase v\nwhen Integer, String then 1\nelse\n  2\nend\n"

    expect(findings(body)).to eq([])
  end

  # Ruby: `:miss`. The type is unchanged, which #4032 stays open for.
  it "leaves the type as the loop's rebinds give it" do
    source = program("v = s.mixed[k]\nwhile s.flag\n  v = s.mixed[:x]\nend\nRigor.dump_type(v ? :hit : :miss)\n")
    result = analyze(source, sig: { "src.rbs" => LoopReportDoubtPrograms::SIG })

    expect(result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)).to eq(["dump_type: :hit"])
  end
end
