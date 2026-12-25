# frozen_string_literal: true

require "spec_helper"

# Issue #4032 — ADR-101's optimistic-read mark across a `while` / `until` loop's edges. A rebind through the loop's
# fixpoint keeps the mark that the scope before the loop, or any pass's fall-through, `next` or `break` exit, holds;
# past a loop whose condition cannot be falsey only the `break` scopes count.
#
# Every program declares `v` as a lookup whose miss is `nil`. The Ruby witness after each is what CRuby 4.0.10 reaches
# when every lookup misses (`Src#mixed` answers `{}`) and `Src#flag` answers true once: `:miss` means a fold to `:hit`
# would be a false statement about a correct program.
module LoopExitMarkPrograms
  SIG = <<~RBS
    class Src
      def mixed: () -> Hash[Symbol, Integer | String]
      def flag: () -> bool
    end
  RBS

  # A condition on the loop's exit edge does not remove the mark: `nil` passes it.
  RESTORED = {
    "a `while v.is_a?(String)` loop" => <<~RUBY, # :miss
      v = Src.new.mixed[k]
      while v.is_a?(String)
        v = Src.new.mixed[:x]
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a `while` loop the body runs" => <<~RUBY, # :miss
      v = Src.new.mixed[k]
      s = Src.new
      while s.flag
        v = Src.new.mixed[:x]
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "an `until` loop" => <<~RUBY, # :miss
      v = Src.new.mixed[k]
      s = Src.new
      until !s.flag
        v = Src.new.mixed[:x]
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a `begin … end while` loop" => <<~RUBY, # :miss
      v = Src.new.mixed[k]
      s = Src.new
      begin
        v = Src.new.mixed[:x]
      end while s.flag
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a `begin … end while` loop whose first pass can break before the write" => <<~RUBY, # :miss
      v = 1
      s = Src.new
      begin
        break if k
        v = Src.new.mixed[:x]
      end while s.flag
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a `next` exit" => <<~RUBY, # :miss
      v = 1
      s = Src.new
      while s.flag
        if k
          v = 2
          next
        end
        v = Src.new.mixed[:x]
        next
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a `break` exit of a loop the condition can end" => <<~RUBY, # :miss
      v = 1
      s = Src.new
      while s.flag
        v = Src.new.mixed[:x]
        break
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a `break` only the widened pass reaches" => <<~RUBY, # :miss
      v = 1
      n = 0
      while n < 100
        n += 1
        if n > 5
          v = Src.new.mixed[:x]
          break
        end
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a local bound only by a second pass" => <<~RUBY, # :miss
      u = 1
      v = 1
      n = 0
      while n < 2
        u = v
        v = Src.new.mixed[:x]
        n += 1
      end
      Rigor.dump_type(u ? :hit : :miss)
    RUBY
    "a `break` out of an endless loop" => <<~RUBY, # :miss
      v = 1
      while true
        v = Src.new.mixed[:x]
        break
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a `break` out of an endless loop before the write" => <<~RUBY, # :miss
      v = Src.new.mixed[k]
      s = Src.new
      while true
        break unless s.flag
        break if k == :never
        v = 1 if k
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    "a local the endless loop's body binds first" => <<~RUBY # :miss
      while true
        z = Src.new.mixed[:x]
        break
      end
      Rigor.dump_type(z ? :hit : :miss)
    RUBY
  }.freeze

  # An instance variable bound only by a second pass, and the mark the loop's own rebind of an ivar already kept.
  IVARS = {
    "an instance variable bound only by a second pass" => <<~RUBY, # :miss
      @u = 1
      @v = 1
      n = 0
      while n < 2
        @u = @v
        @v = Src.new.mixed[:x]
        n += 1
      end
      Rigor.dump_type(@u ? :hit : :miss)
    RUBY
    "an instance variable (guard: it held the mark before this fix)" => <<~RUBY # :miss
      @v = Src.new.mixed[k]
      s = Src.new
      while s.flag
        @v = Src.new.mixed[:x]
      end
      Rigor.dump_type(@v ? :hit : :miss)
    RUBY
  }.freeze
end

RSpec.describe "optimistic-read marks across a loop's edges (#4032)", type: :runner do
  def findings(source)
    analyze(source, sig: { "src.rbs" => LoopExitMarkPrograms::SIG })
      .diagnostics.sort_by { |d| [d.line, d.column] }
      .map { |d| d.rule == "dump.type" ? d.message : d.rule }
  end

  def method_of(body) = "class Probe\n  def m(k)\n#{body.gsub(/^/, '    ')}  end\nend\n"

  LoopExitMarkPrograms::RESTORED.merge(LoopExitMarkPrograms::IVARS).each do |name, body|
    it "keeps the miss arm after #{name}" do
      expect(findings(method_of(body))).to eq(["dump_type: :hit | :miss"])
    end
  end

  it "keeps the value of the scope before a loop that may run no pass" do
    # Ruby: :miss, since `flag` answers false here and the lookup before the loop misses.
    program = <<~RUBY
      v = Src.new.mixed[k]
      while Src.new.flag
        v = 1
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit | :miss"])
  end

  it "drops the mark before an endless loop that writes a plain value before every `break`" do
    # Ruby: :hit, and the loop can only be left after `v = 1`.
    program = <<~RUBY
      v = Src.new.mixed[k]
      while true
        v = 1
        break
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit", "flow.always-truthy-condition"])
  end

  it "marks no name that no source marks" do
    # Ruby: false, and "z" is never printed.
    program = <<~RUBY
      v = 0
      s = Src.new
      while s.flag
        v = 1
      end
      Rigor.dump_type(v.nil?)
      puts "z" if v.nil?
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: false"])
  end

  it "leaves the mark of a name the loop does not rebind" do
    # Ruby: :miss.
    program = <<~RUBY
      v = Src.new.mixed[k]
      n = 0
      while n < 3
        n += 1
      end
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit | :miss"])
  end

  # The rule counts every exit of a pass, a `break` included, so a later pass's entry holds the mark although Ruby
  # never runs another pass after a `break`. A mark only withholds a fold.
  it "enters a later pass with the mark a `break` exit held" do
    program = <<~RUBY
      v = 1
      n = 0
      while n < 3
        Rigor.dump_type(v ? :hit : :miss)
        n += 1
        if k
          v = Src.new.mixed[:x]
          break
        end
      end
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit | :miss"])
  end
end
