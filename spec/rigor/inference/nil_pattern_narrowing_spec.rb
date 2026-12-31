# frozen_string_literal: true

require "spec_helper"

# Issue #4385 — a pattern with a `nil` alternative takes `nil` out of a subject of any type on the edge the pattern did
# not match, as `when nil` does.
RSpec.describe "nil pattern narrowing", type: :runner do
  let(:sig) { { "job.rbs" => "class Job\n  def a: (String?) -> untyped\n  @v: String?\nend\n" } }

  def method_body(body, prelude: "")
    <<~RUBY
      require "rigor/testing"
      include Rigor::Testing
      #{prelude}
      class Job
        def a(s)
          #{body}
        end
      end
    RUBY
  end

  def dumps(body, prelude: "")
    analyze(method_body(body, prelude: prelude), sig: sig).diagnostics.filter_map do |d|
      d.message.delete_prefix("dump_type: ") if d.rule == "dump.type"
    end
  end

  def rules(body)
    analyze(method_body(body), sig: sig).diagnostics.map(&:rule)
  end

  {
    "the `else` of `in nil`" => "case s\nin nil then 1\nelse s.upcase\nend",
    "a later clause" => "case s\nin nil then 1\nin _ then s.upcase\nend",
    "the failing edge of `expr in nil`" => "if s in nil then 1 else s.upcase end",
    "past a `return` on `expr in nil`" => "return if s in nil\ns.upcase",
    "an alternation that holds `nil`" => "case s\nin nil | \"\" then 1\nelse s.upcase\nend",
    "parentheses and `=> x`" => "case s\nin (nil) => x then 1\nelse s.upcase\nend"
  }.each do |title, body|
    it "reports no nil receiver in #{title}" do
      expect(rules(body)).to eq([])
    end
  end

  it "still reports a use of the subject inside the `nil` arm" do
    expect(rules("case s\nin nil then s.upcase\nelse 1\nend")).to eq(["call.possible-nil-receiver"])
  end

  it "takes `nil` out of the unmatched edge and leaves the matched one as it was" do
    body = <<~RUBY
      case s
      in nil then dump_type(s)
      else dump_type(s)
      end
      case s
      in nil | "" then dump_type(s)
      else dump_type(s)
      end
    RUBY
    expect(dumps(body)).to eq(["String?", "String", "String?", "String"])
  end

  it "takes `nil` out where it is the right-hand side of an alternation" do
    body = <<~RUBY
      case s
      in String | nil then 1
      else dump_type(s)
      end
      return if s in "a" | nil
      dump_type(s)
    RUBY
    expect(dumps(body)).to eq(%w[String String])
  end

  it "takes `true` and `false` out beside `nil`" do
    body = <<~RUBY
      v = s ? s.dup : [true, nil].sample
      case v
      in nil | true then 1
      else dump_type(v)
      end
    RUBY
    expect(dumps(body)).to eq(["String"])
  end

  it "takes `false` out beside `nil`" do
    body = <<~RUBY
      v = s ? s.dup : [false, nil].sample
      case v
      in nil | false then 1
      else dump_type(v)
      end
    RUBY
    expect(dumps(body)).to eq(["String"])
  end

  # Only `nil` is narrowed for a type that is no union of literals (issue #4385).
  %w[true false].each do |literal|
    it "leaves the type alone for a `#{literal}` alone" do
      body = <<~RUBY
        v = s ? s.dup : #{literal}
        case v
        in #{literal} then 1
        else dump_type(v)
        end
        dump_type(v) unless v in #{literal}
      RUBY
      expect(dumps(body)).to eq(["String | #{literal}", "String | #{literal}"])
    end
  end

  describe "the unmatched edge of a `case … in` clause" do
    let(:string) { Rigor::Type::Combinator.nominal_of("String") }
    let(:nilable) { Rigor::Type::Combinator.union(string, Rigor::Type::Combinator.constant_of(nil)) }
    let(:cause) { Rigor::Inference::OptimisticOrigin::IMPLICITLY_RETURNS_NIL }

    def unmatched_of(source, scope)
      case_node = Prism.parse(source).value.statements.body.last
      clause = case_node.conditions.first
      Rigor::Inference::Narrowing.case_clause_scopes(case_node.predicate, clause, scope, 0, nil).last
    end

    # A marked binding was read as never missing, and `miss:` is what a miss would answer. The doubt stays where that
    # answer passes the unmatched edge, and goes where the pattern excludes it, as under `when nil`.
    it "keeps the optimistic mark of a local whose miss passes" do
      scope = Rigor::Scope.empty.with_local(:y, nilable).with_optimistic_local(:y, cause, miss: true)
      unmatched = unmatched_of("y = 1\ncase y\nin nil then 1\nend", scope)

      expect(unmatched.local(:y)).to eq(string)
      expect(unmatched.optimistic_local(:y)).to eq(cause)
    end

    it "drops the optimistic mark of a local whose miss is the `nil` it excludes" do
      scope = Rigor::Scope.empty.with_local(:y, nilable).with_optimistic_local(:y, cause, miss: nil)

      expect(unmatched_of("y = 1\ncase y\nin nil then 1\nend", scope).optimistic_local(:y)).to be_nil
    end

    it "keeps the optimistic mark of an instance variable whose miss passes" do
      scope = Rigor::Scope.empty.with_ivar(:@y, nilable).with_optimistic_ivar(:@y, cause, miss: true)
      unmatched = unmatched_of("case @y\nin nil then 1\nend", scope)

      expect(unmatched.ivar(:@y)).to eq(string)
      expect(unmatched.optimistic_ivar(:@y)).to eq(cause)
    end

    # A local a class guard narrowed from a gradual union stays marked past every later test of it (issue #4353).
    it "keeps the gradual narrowing mark of a local" do
      scope = Rigor::Scope.empty.with_local(:y, nilable).with_gradual_narrowing_mark(:y)
      unmatched = unmatched_of("y = 1\ncase y\nin nil then 1\nend", scope)

      expect(unmatched.local(:y)).to eq(string)
      expect(unmatched.gradual_narrowing?(:y)).to be(true)
    end

    it "is the scope as it was where nothing leaves the subject" do
      scope = Rigor::Scope.empty.with_local(:y, string)

      expect(unmatched_of("y = 1\ncase y\nin nil then 1\nend", scope)).to equal(scope)
    end
  end

  # A `when` of a number range marks the subject as maybe no `Integer`, and a `nil` pattern past it keeps the mark.
  it "keeps the range mark of the subject past `case … in nil`" do
    expect(analyze(<<~RUBY).diagnostics.map(&:rule)).to eq([])
      class D
        def two(n)
          case n
          when nil, 1..5
            case n
            in nil then 0
            else n.times { |i| i }
            end
          end
        end
      end
    RUBY
  end

  it "keeps the match globals, which `nil ===` does not touch" do
    body = <<~RUBY
      t = ARGV.empty? ? nil : ARGV.join
      u = ARGV.empty? ? nil : ARGV.join
      return unless s =~ /(x)/
      case t
      in nil then 1
      else dump_type($1)
      end
      return if u in nil
      dump_type($1)
    RUBY
    expect(dumps(body)).to eq(%w[String String])
  end

  {
    "a guard" => "in nil if s.to_s.empty?",
    "an array pattern" => "in [nil]",
    "a hash pattern" => "in {a: nil}",
    "a find pattern" => "in [*, nil, *]",
    "a pinned expression" => "in ^(nil)",
    "a pinned variable" => "in ^other"
  }.each do |title, clause|
    it "proves nothing by #{title}" do
      body = <<~RUBY
        other = nil
        case s
        #{clause} then 1
        else dump_type(s)
        end
      RUBY
      expect(dumps(body)).to eq(["String?"])
    end
  end

  it "narrows neither edge from a clause that may run code on" do
    body = <<~RUBY
      case s
      in Hook then 1
      in nil then dump_type(s)
      else dump_type(s)
      end
    RUBY
    expect(dumps(body, prelude: "class Hook\n  def self.===(_) = false\nend")).to eq(["String?", "String?"])
  end

  {
    "a class with its own ===" => ["class Hook\n  def self.===(_) = false\nend", "nil | Hook"],
    "a regexp" => ["", "nil | /a/"]
  }.each do |title, (prelude, pattern)|
    it "proves nothing by an alternative that is #{title}" do
      body = "if s in #{pattern} then 1 else dump_type(s) end"
      expect(dumps(body, prelude: prelude)).to eq(["String?"])
    end
  end

  it "leaves an alternation that holds `nil` alone past a clause that may run code" do
    body = <<~RUBY
      case s
      in Hook then 1
      in nil | Array then 2
      else dump_type(s)
      end
    RUBY
    expect(dumps(body, prelude: "class Hook\n  def self.===(_) = false\nend")).to eq(["String?"])
  end

  it "leaves the unmatched edge alone before a clause that may run code" do
    body = <<~RUBY
      case s
      in nil | Array then 2
      in ^s then 2
      else dump_type(s)
      end
    RUBY
    expect(dumps(body)).to eq(["String?"])
  end

  it "proves nothing in a chain that writes the subject" do
    expect(dumps("if (s in nil) ? (s = nil) : true\n  dump_type(s)\nend")).to eq(["String?"])
  end

  it "narrows an instance variable of such a type as `when nil` does" do
    body = <<~RUBY
      @v = s
      case @v
      in nil then 1
      else dump_type(@v)
      end
      case @v
      when nil then 1
      else dump_type(@v)
      end
    RUBY
    expect(dumps(body)).to eq(%w[String String])
  end

  it "keeps `nil` on the unmatched edge of an instance variable that holds a finite union of literals" do
    expect(analyze(<<~RUBY).diagnostics.filter_map { |d| d.message if d.rule == "dump.type" }).to eq(["dump_type: :a?"])
      require "rigor/testing"
      include Rigor::Testing
      class Job
        def initialize = (@o = ARGV.empty? ? :a : nil)
        def run
          case @o
          in nil then 1
          else dump_type(@o)
          end
        end
      end
    RUBY
  end

  # A finite union of literals is the literal patterns' own, so its instance-variable rule stands.
  {
    "a `nil` no member matches, in the body" => ["ARGV.empty? ? :a : :b", "nil", "dump_type(@o)", "1", ":a | :b"],
    "an alternation, on the failing edge" => ["ARGV.empty? ? :a : nil", "nil | Array", "1", "dump_type(@o)", ":a?"]
  }.each do |title, (value, pattern, body, other, expected)|
    it "keeps an instance variable of literals past #{title}" do
      diagnostics = analyze(<<~RUBY).diagnostics
        require "rigor/testing"
        include Rigor::Testing
        class Job
          def initialize = (@o = #{value})
          def run
            case @o
            in #{pattern} then #{body}
            else #{other}
            end
          end
        end
      RUBY
      expect(diagnostics.filter_map { |d| d.message if d.rule == "dump.type" }).to eq(["dump_type: #{expected}"])
    end
  end

  %w[h[:k] s.foo].each do |subject|
    it "narrows `case #{subject}` as `when nil` does" do
      body = <<~RUBY
        h = { k: s }
        case #{subject}
        in nil then 1
        else dump_type(#{subject})
        end
        case #{subject}
        when nil then 1
        else dump_type(#{subject})
        end
      RUBY
      first, second = dumps(body)
      expect(first).to eq(second)
    end
  end

  # What only the `nil` pattern's narrowing leaves dead is not reported, as for every literal pattern (issue #4255).
  {
    "an `else`" => "case s\nin nil then 1\nin String then 2\nelse 3\nend",
    "a repeated clause" => "case s\nin nil then 1\nin nil then 2\nelse 3\nend"
  }.each do |title, body|
    it "reports no unreachable clause for #{title}" do
      expect(rules(body)).not_to include("flow.unreachable-clause")
    end
  end
end
