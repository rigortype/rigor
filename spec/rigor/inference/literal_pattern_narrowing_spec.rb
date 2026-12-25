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
