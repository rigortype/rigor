# frozen_string_literal: true

require "spec_helper"

# Issue #4385 — `in nil`, `in true` and `in false` take that value out of a subject of any type on the edge the pattern
# did not match, as `when nil` does.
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
    expect(rules("case s\nin nil then s.upcase\nelse 1\nend")).to eq(["call.undefined-method"])
  end

  it "leaves `nil` on the matched edge and narrows it only where the pattern holds nothing else" do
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
    expect(dumps(body)).to eq(["nil", "String", "String?", "String"])
  end

  it "takes `true` out of a type that is not a finite union of literals" do
    body = <<~RUBY
      v = s ? s.dup : true
      case v
      in true then 1
      else dump_type(v)
      end
    RUBY
    expect(dumps(body)).to eq(["String"])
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

  it "narrows only the matched edge before a clause that may run code" do
    body = <<~RUBY
      case s
      in nil then dump_type(s)
      in ^s then 2
      else dump_type(s)
      end
    RUBY
    expect(dumps(body)).to eq(["nil", "String?"])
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
