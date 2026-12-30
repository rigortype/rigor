# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #4255 — a literal value pattern (`in :add`, `expr in 1 | 2`) narrows a finite union of value literals, as
# `when` and `===` do.
RSpec.describe "literal pattern narrowing", type: :runner do
  def union_of(values)
    Rigor::Type::Combinator.union(*values.map { |value| Rigor::Type::Combinator.constant_of(value) })
  end

  def edges(predicate, subject_type)
    scope = Rigor::Scope.empty.with_local(:x, subject_type).with_local(:y, union_of([:add]))
    node = Prism.parse(predicate, scopes: [%i[x y]]).value.statements.body.first
    Rigor::Inference::Narrowing.predicate_scopes(node, scope).map { |edge| edge.local(:x) }
  end

  # The values the pattern matches, asked of Ruby itself.
  def matched_in_ruby(pattern, values)
    test = eval("->(x) { x in #{pattern} }", binding, __FILE__, __LINE__) # rubocop:disable Security/Eval
    values.select { |value| test.call(value) }
  end

  describe "`expr in pattern`" do
    [
      [%i[add sub], ":add"], [%i[add sub mul], ":add | :sub"], [%i[add sub], "(:add)"], [%i[add sub], ":add => z"],
      [%i[add sub mul], "(:add | :sub) => z"], [[1, 2], "1"], [[1, 2, 3], "1 | 3"], [%w[add sub], "\"add\""],
      [[nil, true, false], "nil"], [[nil, true, false], "true | false"], [[:add, 1, "add", nil], "1 | \"add\""]
    ].each do |values, pattern|
      it "narrows #{values.inspect} under `in #{pattern}` and its negation" do
        matched = matched_in_ruby(pattern, values)
        truthy = union_of(matched)
        falsey = union_of(values - matched)

        expect(edges("x in #{pattern}", union_of(values))).to eq([truthy, falsey])
        expect(edges("!(x in #{pattern})", union_of(values))).to eq([falsey, truthy])
      end
    end

    it "leaves any other pattern alone" do
      type = union_of(%i[add sub])
      ["^y", "Symbol", "[:add]", "{ a: :add }", "1..2", "/add/", ":add | Symbol", ":add | ^y", "z",
       ":\"a\#{y}\""].each do |pattern|
        edges = edges("x in #{pattern}", type)
        expect(edges.last).to eq(type), pattern unless pattern == "Symbol"
        expect(edges.first).to eq(type), pattern
      end
    end

    it "leaves a subject alone when a member is no trusted value" do
      [Rigor::Type::Combinator.nominal_of("Symbol"), Rigor::Type::Combinator.untyped,
       Rigor::Type::Combinator.constant_of(1.0)].each do |member|
        type = Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(:add), member)
        expect(edges("x in :add", type)).to eq([type, type])
      end
    end

    it "leaves a subject alone in a chain that writes it" do
      type = union_of([nil, 1])
      expect(edges("(x in 1) && [x = 2]", type).first).to eq(type)
      expect(edges("(x in nil) || [x = 2]", type).last).to eq(type)
      expect(edges("(x in 1) && [y]", type).first).to eq(union_of([1]))
    end

    it "leaves a subject alone when the pattern binds its name" do
      type = union_of(%i[add sub])
      expect(edges("x in :add => x", type).last).to eq(type)
    end
  end

  def dumps(source)
    analyze(source).diagnostics.filter_map do |d|
      d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type")
    end
  end

  def reported(source)
    analyze(source).diagnostics.map { |d| [d.line, d.rule] }
  end

  it "narrows each clause and the `else` of a `case`" do
    expect(dumps(<<~RUBY)).to eq([":add", ":mul | :sub", ":add | :sub", ":mul"])
      require "rigor/testing"
      include Rigor::Testing
      o = [:add, :sub, :mul].sample
      case o
      in :add then dump_type(o)
      else dump_type(o)
      end
      case o
      in :add | :sub then dump_type(o)
      else dump_type(o)
      end
    RUBY
  end

  it "narrows nothing for a guarded clause" do
    expect(dumps(<<~RUBY)).to eq([":add | :sub", ":add | :sub", ":add | :sub", ":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      o = [:add, :sub].sample
      case o
      in :add if ARGV.empty? then dump_type(o)
      else dump_type(o)
      end
      case o
      in :add unless ARGV.empty? then dump_type(o)
      else dump_type(o)
      end
    RUBY
  end

  it "narrows the guard spellings of `expr in pattern`" do
    expect(dumps(<<~RUBY)).to eq([":add", ":add", ":add", ":add"])
      require "rigor/testing"
      include Rigor::Testing
      o = [:add, :sub].sample
      dump_type(o) if (o in :add) && ARGV.empty?
      [o].each do |b|
        next unless b in :add
        dump_type(b)
      end
      unless o in :sub
        dump_type(o)
      end
      raise "no" unless o in :add
      dump_type(o)
    RUBY
  end

  it "narrows an instance variable only where the pattern matched" do
    expect(dumps(<<~RUBY)).to eq([":add", ":add | :sub", ":add", ":add | :sub", ":add | :sub", ":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      class Box
        def initialize = (@o = ARGV.empty? ? :add : :sub)
        def m
          case @o
          in :add then dump_type(@o)
          else dump_type(@o)
          end
          if @o in :add then dump_type(@o) else dump_type(@o) end
          if @o in :turbo then dump_type(@o) end
          dump_type(@o)
        end
      end
    RUBY
  end

  it "leaves a global and a constant alone, as a literal test does" do
    expect(dumps(<<~RUBY)).to eq([":add | :sub"] * 4)
      require "rigor/testing"
      include Rigor::Testing
      O = ARGV.empty? ? :add : :sub
      $o = ARGV.empty? ? :add : :sub
      dump_type(O) if O in :add
      dump_type($o) if $o in :add
      case O
      in :add then dump_type(O)
      end
      case $o
      in :add then dump_type($o)
      end
    RUBY
  end

  it "reports nothing for a lookup a literal pattern guards" do
    expect(analyze(<<~RUBY).diagnostics.map(&:rule)).to eq([])
      class Pat
        ADD = { add: "plus" }.freeze
        def initialize = (@ops = ARGV.map { |s| s == "+" ? :add : :sub })

        def a
          @ops.each do |o|
            case o
            in :add then l = ADD[o]; puts l.upcase
            else nil
            end
          end
        end

        def b = @ops.each { |o| if o in :add then l = ADD[o]; puts l.upcase end }
        def c = @ops.each { |o| next unless o in :add; l = ADD[o]; puts l.upcase }
      end
    RUBY
  end

  # With no `else` a miss raises, so only a match falls through; a rescued miss keeps every member.
  it "keeps the members a rescued miss can bring past a `case` with no `else`" do
    expect(dumps(<<~RUBY)).to eq([":add", ":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      p = ARGV.empty? ? :add : :sub
      case p
      in :add then 1
      end
      dump_type(p)
      o = ARGV.empty? ? :add : :sub
      case o
      in :add then 1
      end rescue nil
      dump_type(o)
    RUBY
  end

  # A lookup read as never nil may still miss, so no clause past a literal pattern is read as dead for the miss.
  it "keeps the doubt of an optimistic lookup past a literal pattern" do
    program = <<~RUBY
      OPS = [:add, :sub, :mul].freeze
      o = OPS[ARGV.size]
      case o
      in :add then 1
      else
        case o
        when :mul then 2
        when :sub then 3
        else puts "none"
        end
      end
      w = OPS[ARGV.size]
      unless w in :add
        case w
        when :mul then 2
        when :sub then 3
        else puts "none"
        end
      end
    RUBY
    expect(analyze(program).diagnostics.map(&:rule)).to eq([])
  end

  # A guard or a pin runs code that may give the variable another value, through a closure or another object too,
  # which the scopes past it do not show: from such a clause on a literal clause narrows nothing, and no literal clause
  # removes a member from a later one or from the `else`.
  describe "a case with a guarded or pinned clause" do
    it "is silent past a guard whose call writes the instance variable" do
      expect(reported(<<~RUBY)).to eq([])
        class Box
          def initialize = (@v = nil)
          def load = (@v = 3; false)
          def m
            case @v
            in nil if load then puts "never"
            in nil then puts @v + 1; puts "loaded" if @v
            in Integer then puts @v
            end
          end
        end
      RUBY
    end

    it "is silent past a pin whose call writes the instance variable" do
      expect(reported(<<~RUBY)).to eq([])
        class Box
          def initialize = (@o = ARGV.empty? ? :sub : :add)
          def advance = (@o = :add; :zzz)
          def m
            case @o
            in ^(advance) then puts "never"
            in :sub
              puts "changed" if @o == :add
            else puts "else"
            end
          end
        end
      RUBY
    end

    it "is silent past a guard that writes the local" do
      expect(reported(<<~RUBY)).to eq([])
        o = ARGV.empty? ? :sub : :add
        case o
        in Symbol if (o = :add) && ARGV.empty? then puts "never"
        in :sub
          puts "changed" if o == :add
        end
      RUBY
    end

    it "is silent past a block in a pin that writes the local" do
      expect(reported(<<~RUBY)).to eq([])
        o = ARGV.empty? ? 1 : 2
        case o
        in ^([5].each { |x| o = 2 }.first) then puts "never"
        in 1
          puts "two" if o == 2
        end
      RUBY
    end

    it "is silent in the `else`, after a literal clause before the guard" do
      expect(reported(<<~RUBY)).to eq([])
        o = ARGV.empty? ? :sub : :add
        case o
        in :add then puts "a"
        in Symbol if (o = :add) && ARGV.empty? then puts "never"
        else puts "x" if o == :add
        end
      RUBY
    end

    it "is silent past a guard that hands `self` to another object" do
      expect(reported(<<~RUBY)).to eq([])
        class Loader
          def fill(store) = (store.set(3); ARGV.empty?)
        end
        class Store
          def initialize = (@v = nil)
          def set(x) = (@v = x)
          def fetch(loader)
            case @v
            in nil if loader.fill(self) then puts "filled"
            in nil then puts @v + 1; puts "loaded" if @v
            in Integer then puts @v
            end
          end
        end
      RUBY
    end

    it "is silent past a guard that calls a stored closure" do
      expect(reported(<<~RUBY)).to eq([])
        class Conn
          def initialize
            @state = :idle
            @on_open = -> { @state = :open; false }
          end
          def step
            case @state
            in :idle if @on_open.call then puts "never"
            in :idle then puts "opened" if @state == :open
            in :open then puts "open"
            end
          end
        end
        def walk(first)
          state = :start
          advance = -> { state = :middle; false }
          state = first ? :start : :middle
          case state
          in :start if advance.call then puts "never"
          in :start then puts "moved" if state == :middle
          in :middle then puts "mid"
          end
        end
      RUBY
    end

    # The first such clause counts, not the last.
    it "is silent between two guarded clauses" do
      expect(reported(<<~RUBY)).to eq([])
        class Box
          def initialize = (@v = nil)
          def load = (@v = 3; false)
          def m
            case @v
            in nil if load then puts "never"
            in nil then puts @v + 1
            in Integer if load then puts "never"
            in Integer then puts 1
            end
          end
        end
      RUBY
    end

    it "is silent past a lambda or an interpolation in a pattern" do
      expect(reported(<<~'RUBY')).to eq([])
        def walk(first)
          state = :start
          advance = -> { state = :middle; false }
          state = first ? :start : :middle
          case state
          in ->(_) { advance.call } then puts "never"
          in :start then puts "moved" if state == :middle
          in :middle then puts "mid"
          end
          word = "start"
          shift = -> { word = "middle"; "x" }
          word = first ? "start" : "middle"
          case word
          in "#{shift.call}" then puts "never"
          in "start" then puts "moved" if word == "middle"
          in "middle" then puts "mid"
          end
        end
      RUBY
    end

    it "narrows nothing in a guarded clause's own body, and nothing after it" do
      expect(dumps(<<~RUBY)).to eq([":add | :sub", ":add | :sub", ":add | :sub"])
        require "rigor/testing"
        include Rigor::Testing
        o = [:add, :sub].sample
        case o
        in :add if ARGV.empty? then dump_type(o)
        in :sub then dump_type(o)
        else dump_type(o)
        end
      RUBY
    end

    it "narrows past a pin of a literal" do
      expect(dumps(<<~RUBY)).to eq([":sub"])
        require "rigor/testing"
        include Rigor::Testing
        o = [:add, :sub].sample
        case o
        in ^(3) then 1
        in :add then 2
        else dump_type(o)
        end
      RUBY
    end

    it "narrows no literal clause past a pin of an instance variable a subclass may set" do
      expect(reported(<<~RUBY)).to eq([])
        class Job
          def initialize = (@v = nil; @s = :a)
          def fill = (@v = 3)
          def run
            case @v
            in ^@s then puts "never"
            in nil then puts @v + 1
            end
          end
        end
        class Sub < Job
          def initialize = (super; @s = ->(_) { fill; false })
        end
        Sub.new.run
      RUBY
    end

    it "narrows past a library's class or module that answers === as core does" do
      expect(dumps(<<~RUBY)).to eq([":sub"])
        require "rigor/testing"
        include Rigor::Testing
        o = [:add, :sub].sample
        case o
        in Integer then 1
        in Float | Comparable then 2
        in [Integer, x] then x
        in :add then 3
        else dump_type(o)
        end
      RUBY
    end

    {
      "a project class" => ["class Plain; end", "Plain"],
      "a project module" => ["module Marker; end", "Marker"],
      "a library class the project reopens" => ["class Integer; end", "Integer"],
      "a class built by `Class.new`" => ["Built = Class.new(StandardError)", "Built"],
      "a pin of a constant" => ["LIMIT = 3", "^(LIMIT)"],
      "a class with its own ===" => ["class Hook; def self.===(_) = false; end", "Hook"],
      "a subclass of such a class" => ["class Base; def self.===(_) = false; end\nclass Hook < Base; end", "Hook"],
      "a constant holding an object" => ["Hook = Object.new", "Hook"],
      "an array pattern over such a constant" => ["Hook = Object.new", "[Hook]"],
      "a pin of such a constant" => ["Hook = Object.new", "^(Hook)"],
      "a pin of a variable holding an object" => ["hook = Object.new", "^hook"],
      "a pin of a variable holding a literal" => ["limit = 3", "^limit"],
      "a library class the project extends" => ["module Own; def ===(_) = false; end\nFloat.extend(Own)", "Float"],
      "a library class the project gives its own ===" => ["def Float.===(_) = false", "Float"]
    }.each do |title, (definition, pattern)|
      it "narrows no literal clause past #{title}" do
        expect(dumps(<<~RUBY)).to eq([":add | :sub"])
          require "rigor/testing"
          include Rigor::Testing
          #{definition}
          o = [:add, :sub].sample
          case o
          in #{pattern} then 1
          in :add then 2
          else dump_type(o)
          end
        RUBY
      end
    end

    # Analysed in memory, where no census of constant writes is seeded.
    it "narrows no literal clause past another name for a library class" do
      expect(dumps(<<~RUBY)).to eq([":add | :sub"])
        require "rigor/testing"
        include Rigor::Testing
        Number = Integer
        o = [:add, :sub].sample
        case o
        in Number then 1
        in :add then 2
        else dump_type(o)
        end
      RUBY
    end

    # A name inside a module is found by the census of constant writes alone, and a `sig/` declaration writes
    # nothing in the source.
    {
      "another name for a library class, written in a module" => ["module M; Number = Integer; end", "M::Number", {}],
      "a class only the project's `sig/` declares" => ["", "Marker", { "marker.rbs" => "class Marker\nend\n" }]
    }.each do |title, (definition, pattern, sig)|
      it "analysed as files, narrows no literal clause past #{title}" do
        source = <<~RUBY
          require "rigor/testing"
          include Rigor::Testing
          #{definition}
          o = [:add, :sub].sample
          case o
          in #{pattern} then 1
          in :add then 2
          else dump_type(o)
          end
        RUBY
        diagnostics = analyze(files: { "code.rb" => source }, sig: sig).diagnostics
        expect(diagnostics.filter_map { |d| d.message if d.rule == "dump.type" }).to eq(["dump_type: :add | :sub"])
      end
    end

    # A `case` the evaluator does not enter is narrowed by another walk, which places its clauses the same way.
    {
      "an array element" => "[%s]",
      "a call argument" => "p(%s)",
      "an interpolation" => '"#{%s}"'
    }.each do |title, wrapper|
      it "narrows no literal clause past such a clause where the `case` is #{title}" do
        value = <<~RUBY
          case @v
              in Hook then "hook"
              in nil then @v + 1
              in Integer then 0
              end
        RUBY
        expect(reported(<<~RUBY)).to eq([])
          class Hook
            def self.===(_other) = ($job.fill; false)
          end
          class Job
            def initialize = (@v = nil)
            def fill = (@v = 3)
            def arg
              #{format(wrapper, value.strip)}
            end
          end
          $job = Job.new
          $job.arg
        RUBY
      end
    end

    it "leaves a subject it cannot narrow alone before such a clause" do
      expect(reported(<<~RUBY)).to eq([])
        o = [:add, :sub]
        case o.sample
        in :add then 1
        in Symbol if ARGV.empty? then 2
        end
      RUBY
    end

    # Class patterns there are #1501: they narrow as before, and the report they draw past a guard stays.
    it "leaves class patterns as they were" do
      expect(dumps(<<~RUBY)).to eq([":a"])
        require "rigor/testing"
        include Rigor::Testing
        o = [1, :a].sample
        case o
        in :zz if ARGV.empty? then 1
        in Symbol then dump_type(o)
        end
      RUBY
      expect(reported(<<~RUBY)).to eq([[7, "call.undefined-method"]])
        class Box
          def initialize = (@v = nil)
          def load = (@v = 3; false)
          def m
            case @v
            in NilClass if load then puts "never"
            in NilClass then puts @v + 1
            in Integer then puts @v
            end
          end
        end
      RUBY
    end

    it "still narrows the body of a literal clause before the guard" do
      expect(dumps(<<~RUBY)).to eq([":add", ":add | :sub"])
        require "rigor/testing"
        include Rigor::Testing
        o = [:add, :sub].sample
        case o
        in :add then dump_type(o)
        in Symbol if (o = [:add, :sub].sample) == :zzz then 2
        else dump_type(o)
        end
      RUBY
    end
  end

  # An operand of an `&&` / `||` chain that writes the variable, or captures into it, leaves the other operands' edges
  # speaking of another value, so no literal pattern in that chain narrows it.
  describe "an `&&` or `||` chain that writes the variable" do
    it "narrows nothing where a class capture binds it on the failing edge" do
      expect(analyze(<<~RUBY).diagnostics.map(&:line)).to eq([])
        v = [nil, 1, "s"].sample
        if (v in nil) || !(v in Integer => v)
          puts v.upcase unless v.nil?
        end
      RUBY
    end

    it "carries the names to an inner chain on the right" do
      expect(dumps(<<~RUBY)).to eq(["1?"])
        require "rigor/testing"
        include Rigor::Testing
        if (v = [nil, 1].sample).class && ((v in 1) && (w = 2))
          dump_type(v)
        end
      RUBY
    end

    it "narrows nothing in a ternary used as a condition" do
      expect(reported(<<~RUBY)).to eq([])
        def cb3(k)
          v = k == 0 ? "s" : 1
          if (v in 1) ? (v = "t") : (v in "s")
            puts "t" if v == "t"
          end
        end
        cb3(1)
        def cb2(k)
          v = k == 0 ? nil : 1
          if v.nil? ? (v = :sub) : (v in 1)
            puts "sub" if v == :sub
            puts v.upcase if k == 0
          end
        end
        cb2(0)
      RUBY
    end

    it "narrows nothing in an `if` used as a condition" do
      expect(reported(<<~RUBY)).to eq([])
        def cb4(k)
          v = k == 0 ? "s" : 1
          if (if v in 1 then v = "t" else v in "s" end)
            puts "t" if v == "t"
          end
        end
        cb4(1)
      RUBY
    end

    it "narrows nothing in a three-part chain that writes it" do
      program = <<~RUBY
        require "rigor/testing"
        include Rigor::Testing
        o = ARGV.empty? ? 2 : false
        if (o in 2) && ((!(o in "b")) && ((o = ARGV.empty? ? "b" : false) in "b" | "b"))
          dump_type(o)
          puts "c1" if o == "b"
        end
        o = ARGV.empty? ? 2 : false
        if (o in 2) && ((!(o in "b")) && ((o = ARGV.empty? ? "b" : false) in "b"))
          dump_type(o)
          puts "c2" if o == "b"
        end
      RUBY
      expect(dumps(program)).to eq(['"b" | 2 | false', '"b" | 2 | false'])
      expect(analyze(program).diagnostics.map(&:rule).uniq).to eq(["dump.type"])
    end
  end

  # The class patterns alone decide what is reported past a literal clause: `in Symbol` is dead here only because
  # `in :a` took the one Symbol.
  it "does not report a class pattern that only a literal's narrowing leaves dead" do
    program = <<~RUBY
      o = ARGV.empty? ? :a : 1
      case o
      in :a then 1
      in Symbol then 2
      in Integer then 3
      end
    RUBY
    expect(analyze(program).diagnostics.map(&:rule)).to eq([])
  end

  # A literal pattern's miss probe drops the doubt of an optimistic instance variable where it cannot be the miss, as
  # the literal tests do, so a second test past it folds.
  it "reads an optimistic instance variable as proven where a miss cannot match" do
    program = <<~RUBY
      class Box
        OPS = [:add, :sub].freeze
        def clause
          @o = OPS[ARGV.size]
          case @o
          in :add then p 1 if @o == :add
          end
        end
        def predicate
          @o = OPS[ARGV.size]
          if @o in :add
            p 1 if @o == :add
          end
        end
      end
    RUBY
    expect(analyze(program).diagnostics.map(&:line)).to eq([6, 12])
  end

  # The `else` and the clauses a literal pattern empties are typed as dead and not reported: `when` reports them, and
  # a report here would be new on a program that was silent.
  describe "flow.unreachable-clause" do
    def unreachable(body)
      source = "o = ARGV.empty? ? :add : :sub\n#{body}"
      analyze(source).diagnostics.filter_map { |d| [d.line, d.message] if d.rule == "flow.unreachable-clause" }
    end

    it "is not reported for what a literal pattern's narrowing leaves dead" do
      expect(unreachable(<<~RUBY)).to eq([])
        case o
        in :zzz then 0
        in :add then 1
        in :add then 2
        in :zzz then 3
        in :sub then 4
        in :add then 5
        in [_] then 6
        else puts "other"
        end
      RUBY
    end

    it "still reports a repeated class pattern that the classes alone leave dead" do
      body = "o = ARGV.empty? ? :add : 1\ncase o\nin :add then 1\nin Integer then 2\nin Integer then 3\nend\n"
      expect(analyze(body).diagnostics.map { |d| [d.line, d.rule] }).to eq([[5, "flow.unreachable-clause"]])
    end

    it "is still reported by `when`" do
      expect(unreachable(<<~RUBY).map(&:first)).to eq([6])
        case o
        when :add then 1
        when :sub then 2
        else
          puts "other"
        end
      RUBY
    end

    it "is still reported for what the class patterns alone leave dead" do
      rows = unreachable(<<~RUBY)
        case o
        in Symbol then 1
        in :add then 2
        else puts "other"
        end
      RUBY
      expect(rows.map(&:first)).to eq([4, 5])

      mixed = "o = ARGV.empty? ? :add : 1\ncase o\nin :add then 1\nin Integer then 2\nin String then 3\nend\n"
      messages = analyze(mixed).diagnostics.map(&:message)
      expect(messages.grep(/can never be String/).size).to eq(1)
    end
  end

  # The value of an exhausted `case` is that of `when`: an `else` still contributes its own.
  it "types the value of an exhausted `case` as `when` does" do
    expect(dumps(<<~RUBY)).to eq(["1 | 2 | nil", "1 | 2", "1 | 2 | nil"])
      require "rigor/testing"
      include Rigor::Testing
      o = ARGV.empty? ? :add : :sub
      a = case o
          in :add then 1
          in :sub then 2
          else nil
          end
      b = case o
          in :add then 1
          in :sub then 2
          end
      c = case o
          when :add then 1
          when :sub then 2
          else nil
          end
      dump_type(a)
      dump_type(b)
      dump_type(c)
    RUBY
  end
end
