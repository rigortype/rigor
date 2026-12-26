# frozen_string_literal: true

require "spec_helper"

# Issue #4032 — ADR-101's optimistic-read mark across a `while` / `until` loop's edges. A rebind through the loop's
# fixpoint keeps the mark that the scope before the loop, or any pass's fall-through or `next` exit, holds, and after
# the loop also a `break` exit's; past a loop whose condition cannot be falsey only the `break` scopes count.
#
# Every program declares `v` as a lookup whose miss is `nil`. The Ruby witness after each is what CRuby 4.0.10 reaches
# when every lookup misses (`Src#mixed` answers `{}`) and `Src#flag` answers true as often as
# the program needs: `:miss` means a fold to `:hit` would be a false
# statement about a correct program.
module LoopExitMarkPrograms
  SIG = <<~RBS
    class Src
      def mixed: () -> Hash[Symbol, Integer | String]
      def flag: () -> bool
      def int: () -> Integer
      def one: () -> Hash[Symbol, 1]
      def ints: () -> Hash[Symbol, Integer]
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
end

# The programs a later pass of the fixpoint decides, for names and instance variables.
module LoopExitMarkPassPrograms
  # One name per pass: `w` holds the lookup only after `u` does, although no type moves after the first pass.
  CHAINS = {
    "three copies, each a pass behind the last" => <<~RUBY, # :miss
      s = Src.new
      w = s.int
      u = s.int
      v = s.int
      while s.flag
        w = u
        u = v
        v = s.mixed[:x]
      end
      Rigor.dump_type(w ? :hit : :miss)
    RUBY
    "four copies, the first marked by the pass before the fixpoint" => <<~RUBY, # :miss
      s = Src.new
      a = s.int
      w = s.int
      u = s.int
      v = s.int
      while s.flag
        a = w
        w = u
        u = v
        v = s.mixed[:x]
      end
      Rigor.dump_type(a ? :hit : :miss)
    RUBY
    "copies that only the pass after the last mark carries to a `break`" => <<~RUBY, # :miss
      s = Src.new
      w = s.int
      u = s.int
      v = s.int
      while true
        break unless s.flag
        w = u
        u = v
        v = s.mixed[:x]
      end
      Rigor.dump_type(w ? :hit : :miss)
    RUBY
    "copies no type of which moves, so only the mark asks for another pass" => <<~RUBY, # :miss
      s = Src.new
      w = s.int
      u = s.int
      v = s.int
      while s.flag
        w = u
        u = v
        v = s.ints[:x]
      end
      Rigor.dump_type(w ? :hit : :miss)
    RUBY
    "four such copies, the last marked by the last pass the cap allows, up to a `break`" => <<~RUBY, # :miss
      s = Src.new
      a = s.int
      w = s.int
      u = s.int
      v = s.int
      while true
        break unless s.flag
        a = w
        w = u
        u = v
        v = s.ints[:x]
      end
      Rigor.dump_type(a ? :hit : :miss)
    RUBY
    "a `break` that reads the mark at the entry of the widened pass" => <<~RUBY # :miss
      v = 1
      w = :a
      n = 0
      while n < 100
        n += 1
        if n > 5
          w = v ? :a : :b
          break
        end
        v = Src.new.mixed[:x]
      end
      Rigor.dump_type(w == :a ? :hit : :miss)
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
      .diagnostics.reject { |d| d.rule == "flow.dead-assignment" }.sort_by { |d| [d.line, d.column] }
      .map { |d| d.rule == "dump.type" ? d.message : d.rule }
  end

  def method_of(body) = "class Probe\n  def m(k)\n#{body.gsub(/^/, '    ')}  end\nend\n"

  LoopExitMarkPrograms::RESTORED.merge(LoopExitMarkPassPrograms::CHAINS, LoopExitMarkPassPrograms::IVARS)
                                .each do |name, body|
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

  # No pass follows a `break`, so the mark its exit holds reaches the continuation and no pass entry.
  it "enters no later pass with the mark a `break` exit held" do
    program = <<~RUBY # v is 1 at every pass entry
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
    expect(findings(method_of(program))).to eq(["dump_type: :hit"])
  end

  it "keeps the scope before a `begin … end while` loop at the entry of its passes" do
    # Ruby: :miss on the first pass, then :hit.
    program = <<~RUBY
      v = Src.new.mixed[k]
      s = Src.new
      begin
        Rigor.dump_type(v ? :hit : :miss)
        v = 1
      end while s.flag
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit | :miss"])
  end

  it "drops the mark before a `begin … end while` loop whose body always overwrites it" do
    # Ruby: :hit, and the body runs before the condition is first tested.
    program = <<~RUBY
      v = Src.new.mixed[k]
      s = Src.new
      begin
        v = 1
      end while s.flag
      Rigor.dump_type(v ? :hit : :miss)
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit"])
  end

  it "keeps an instance variable's mark no `break` arm holds past an endless loop" do
    # Ruby: :hit, since the loop is only left once `@u` holds a value.
    program = <<~RUBY
      s = Src.new
      @u = s.int
      @v = s.int
      while true
        @u = @v
        @v = s.mixed[:x]
        break if @u && s.flag
      end
      Rigor.dump_type(@u ? :hit : :miss)
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit"])
  end

  # Two sources that disagree on a miss keep the mark without either answer, as `Scope#join` does, so the next guard
  # that rebinds drops it. Ruby takes `:miss` when the lookup of the first source misses, in each program below, and
  # reads each so without this rule too.
  it "forgets a miss answer two `break`s disagree on, as a join of two branches does" do
    loop_form = <<~RUBY
      v = 1
      while true
        if k
          v = Src.new.mixed[:x]
          break
        end
        v = !Src.new.mixed[:x].nil?
        break
      end
      unless v == false
        Rigor.dump_type(v ? :hit : :miss)
      end
    RUBY
    branch_form = <<~RUBY
      v = if k
            Src.new.mixed[:x]
          else
            !Src.new.mixed[:x].nil?
          end
      unless v == false
        Rigor.dump_type(v ? :hit : :miss)
      end
    RUBY
    expect([loop_form, branch_form].map { |form| findings(method_of(form)) }).to all(eq(["dump_type: :hit"]))
  end

  it "forgets a miss answer an instance variable's own mark and a `break` arm disagree on" do
    # Ruby: :miss, since `@v` is `nil` and that is no String.
    program = <<~RUBY
      @v = !Src.new.mixed[k].nil?
      while true
        @v = Src.new.mixed[:x]
        break
      end
      unless @v.is_a?(String)
        Rigor.dump_type(@v ? :hit : :miss)
      end
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: :hit"])
  end

  it "keeps a type the settled assumption covers when only a mark is still moving" do
    # Ruby: 1, or nil when the lookup misses. The last pass runs for the marks alone and widens nothing.
    program = <<~RUBY
      s = Src.new
      a = 1
      w = 1
      u = 1
      v = 1
      while s.flag
        a = w
        w = u
        u = v
        v = s.one[:x]
      end
      Rigor.dump_type(w)
    RUBY
    expect(findings(method_of(program))).to eq(["dump_type: 1"])
  end

  # `v2` is marked by the last pass the cap allows, so no pass enters with it. `annotate` re-records the body with
  # what the last pass entered with, which is what `check` reads.
  it "shows `annotate` the entry `check` reads when the cap leaves a mark out of the passes" do
    program = <<~RUBY
      s = Src.new
      v1 = s.int
      v2 = s.int
      v3 = s.int
      v4 = s.int
      v5 = s.int
      while s.flag
        x = v2 ? :hit : :miss
        Rigor.dump_type(x)
        v1 = v2
        v2 = v3
        v3 = v4
        v4 = v5
        v5 = s.mixed[:x]
      end
    RUBY
    source = method_of(program)
    expect(findings(source)).to eq(["dump_type: :hit"])
    expect(annotated_line(source, "x = ")).to end_with("#=> :hit")
  end

  def annotated_line(source, fragment)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "probe.rb"), source)
      Dir.mkdir(File.join(dir, "sig"))
      File.write(File.join(dir, "sig", "src.rbs"), LoopExitMarkPrograms::SIG)
      out = StringIO.new
      Dir.chdir(dir) { Rigor::CLI.new(%w[annotate probe.rb], out: out, err: StringIO.new).run }
      out.string.lines.find { |line| line.include?(fragment) }.rstrip
    end
  end

  # `mode` takes both its values on the second pass, and the pass that the marks alone ask for is the last one: it
  # covers nothing new, so it widens nothing. `v` is a lookup stored every pass, and `u` its copy, tested in the body.
  def modes(open, close)
    <<~RUBY
      s = Src.new
      mode = :a
      u = s.int
      v = s.int
      tag = 1
      #{open}
        tag = u.nil? ? 2 : 1
        u = v
        v = s.ints[:x]
        mode = s.flag ? :a : :b
      #{close}
      puts tag
    RUBY
  end

  def mode_case
    <<~RUBY
      r = case mode
          when :a then 1
          when :b then 2
          end
      r.succ
    RUBY
  end

  it "keeps a `case` over a literal union exhaustive when a mark alone asks for the last pass" do
    # Ruby: 2 or 3.
    expect(findings(method_of("#{modes('while s.flag', 'end')}#{mode_case}"))).to eq([])
  end

  it "keeps it exhaustive for the loop inside an `each`" do
    program = "#{modes("[1].each do\n  while s.flag", "  end\nend")}#{mode_case}"
    expect(findings(method_of(program))).to eq([])
  end

  it "keeps a declared literal return when a mark alone asks for the last pass" do
    sig = "#{LoopExitMarkPrograms::SIG}class Probe\n  def m: (untyped) -> (:a | :b)\nend\n"
    program = method_of("#{modes('while s.flag', 'end')}mode\n")
    expect(analyze(program, sig: { "src.rbs" => sig }).diagnostics.map(&:rule))
      .not_to include("def.return-type-mismatch")
  end

  # An instance variable's own mark stays: joining an arm's mark into it would forget its miss answer, and the guard
  # would then drop the mark, so the fold below would report on the `String` arm Ruby never reaches.
  { "`h[k] || 0`" => "s.mixed[:x] || 0", "a ternary" => "s.flag ? s.mixed[:x] : 3" }.each do |form, value|
    it "keeps an instance variable's own mark when a `break` arm stores #{form}" do
      program = <<~RUBY # Ruby: -2
        s = Src.new
        @a = s.mixed[:zzz]
        while s.flag
          if s.flag
            @a = #{value}
            break
          end
        end
        return 0 if @a.is_a?(String)
        r = @a ? "hit" : :miss
        r.to_proc.arity
      RUBY
      expect(findings(method_of(program))).to eq([])
    end
  end
end
