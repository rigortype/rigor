# frozen_string_literal: true

require "spec_helper"

# Issue #4508 — a global written in a `class`, `module` or `class <<` body kept its earlier type after the body. What
# Ruby does with each program is in the comment or the example's name.
RSpec.describe Rigor::Inference::ClassBodyGlobals, type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule == "dump.type" }
  end

  # `[line, rule]` of the errors and the condition rules, with the first line of `source` as line 1.
  def reports(source)
    diagnostics(source).select { |d| d.severity == :error || d.rule.start_with?("flow.always", "flow.unreach") }
                       .map { |d| [d.line - 2, d.rule] }
  end

  let(:undefined) { "call.undefined-method" }

  {
    "a class" => "class Foo; $x = 5; end",
    "a module" => "module Foo; $x = 5; end",
    "`class << self`" => "class << self; $x = 5; end",
    "`class <<` another object" => "class << Object.new; $x = 5; end",
    "a class whose header names nothing" => "class Object.new::Foo; $x = 5; end",
    "a nested class" => "class Foo; class Bar; module Baz; $x = 5; end; end; end",
    "a class that is a value" => "v = class Foo; $x = 5; end",
    "a class that is an argument" => "puts(class Foo; $x = 5; end)",
    "a class that is an element" => "[1, class Foo; $x = 5; end]",
    "a multiple assignment in a class" => "class Foo; $x, $y = 5, 2; end"
  }.each do |place, code|
    it "binds a global written in #{place} past the body" do
      source = "$x = nil\n#{code}\n$x + 1\ndump_type($x)"
      expect([reports(source), dumps(source).last]).to eq([[], "5"])
    end
  end

  it "reads `class self::X` in a block as the same write in the block reads" do
    source = "$x = nil\nString.class_eval do\n  class self::X; $x = 5; end\n  $x + 1\nend"
    expect(reports(source)).to eq([])
  end

  it "gives a class that is a value the value of its last statement" do
    expect(dumps("$x = nil\nv = class Foo; $x = 5; end\ndump_type(v)")).to eq(["5"])
  end

  it "reports on a global the body sets to nil" do
    expect(reports("$x = 3\nclass Foo; $x = nil; end\n$x + 1")).to eq([[3, undefined]])
  end

  it "keeps a global the body does not write, and its narrowing" do
    expect(reports("$x = nil\nclass Foo; def a; end; end\n$x + 1")).to eq([[3, undefined]])
    expect(reports("$x = nil\nclass Foo; end\n$x + 1")).to eq([[3, undefined]])
    narrowed = "$x = ARGV.empty? ? 1 : nil\nif $x\n  class Foo; ARGV.size; end\n  dump_type($x)\nend"
    expect(dumps(narrowed)).to eq(["1"])
  end

  it "reads what the body wrote to a global narrowed before it" do
    source = "$x = ARGV.empty? ? 1 : nil\nif $x\n  class Foo; $x = 's'; end\n  $x.upcase\n  " \
             "class Bar; $x = nil; end\n  $x.upcase\nend"
    expect(reports(source)).to eq([[6, undefined]])
  end

  # Each reads past a class body as the same code does outside one.
  {
    "`if`" => "$x = 5 if ARGV.empty?",
    "`case`" => "case ARGV.size when 0 then $x = 5 end",
    "`while`" => "while ARGV.shift; $x = 5; end",
    "`rescue`" => "begin; Integer(ARGV.first); rescue ArgumentError; $x = 5; end",
    "`ensure`" => "begin; Integer('1'); ensure; $x = 5; end",
    "`&&`" => "ARGV.empty? && ($x = 5)",
    "`||=`" => "$x ||= 5",
    "`&&=`" => "$x &&= 5",
    "a class in an `if`" => "if ARGV.empty?; class Bar; $x = 5; end; end",
    "a call of a method that writes it" => "set_x"
  }.each do |form, code|
    it "joins a write by #{form} in the body with the earlier value" do
      prologue = "def set_x = $x = 5\n$x = nil\n"
      plain = dumps("#{prologue}#{code}\ndump_type($x)")
      expect(dumps("#{prologue}class Foo; #{code}; end\ndump_type($x)")).to eq(plain)
      expect(reports("#{prologue}class Foo; #{code}; end\n$x.succ")).to eq([]) unless form == "`&&=`"
    end
  end

  it "computes an operator write from the earlier value" do
    expect(dumps("$x = 1\nclass Foo; $x += 5; end\ndump_type($x)")).to eq(["6"])
  end

  it "leaves a write in a `def` in the body to the rules for calls" do
    expect(reports("$x = nil\nclass Foo; def a; $x = 5; end; attr_reader :b; end\n$x + 1")).to eq([[3, undefined]])
  end

  it "leaves a write in a block, and a class body in one, to the rules for blocks" do
    plain = reports("$x = nil\n1.then { $x = 5 }\n$x + 1")
    expect(reports("$x = nil\nClass.new { $x = 5 }\n$x + 1")).to eq(plain)
    expect(reports("$x = nil\n1.then { class << self; $x = 5; end }\n$x + 1")).to eq(plain)
  end

  it "keeps the outer local and instance variable of the same spelling" do
    source = "x = 1\n@x = 1\n$x = nil\nclass Foo; x = nil; @x = nil; $x = 5; end\nx + 1\n@x + 1\n$x + 1"
    expect(reports(source)).to eq([])
    expect(reports("x = nil\n@x = nil\nclass Foo; x = 1; @x = 1; end\nx + 1\n@x + 1"))
      .to eq([[4, undefined], [5, undefined]])
  end

  it "keeps the outer class variable of the same spelling" do
    source = "class K\n  @@x = 1\n  class Foo; @@x = nil; end\n  @@x + 1\nend"
    expect(reports(source)).to eq([])
  end

  describe "a body that raises" do
    it "reports nothing in the clause over the value from before the body" do
      expect(reports("$x = nil\nbegin\n  class Foo; $x = 5; raise; end\nrescue\n  $x + 1\nend")).to eq([])
    end

    it "counts a write the end of the body undoes" do
      body = "class Foo; $x = 5; raise if ARGV.empty?; $x = nil; end"
      expect(reports("$x = nil\nbegin\n  #{body}\nrescue\n  $x + 1\nend")).to eq([])
      expect(reports("$x = nil\nbegin\n  module Bar; #{body}; end\nrescue\n  $x + 1\nend")).to eq([])
    end
  end

  describe "the globals of the frame" do
    # Ruby prints `b`: the match in the body sets the `$~` of the body's own frame.
    it "keeps the match globals across the body" do
      source = "if 'abc' =~ /(b)/\n  class Foo; 'zzz' =~ /(q)/; end\n  dump_type($1)\nend"
      expect(dumps(source)).to eq(["String"])
    end

    it "keeps them from the body" do
      source = "if 'abc' =~ /(b)/\n  class Foo; $x = 1; dump_type($1); end\nend"
      expect(dumps(source)).to eq(["String?"])
    end

    it "keeps a match or a last line in either from the other" do
      expect(dumps("class Foo; raise unless 'abc' =~ /(b)/; end\ndump_type($1)")).to eq(["String?"])
      source = "def a = $_ = 'q'\n$_ = nil\nclass Foo; dump_type($_); end"
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end

    it "keeps `$_` and `$~` across a body that writes them" do
      expect(reports("$_ = 'a'\nclass Foo; $_ = nil; end\n$_.upcase")).to eq([])
      expect(reports("$_ = nil\nclass Foo; $_ = 'b'; end\n$_.upcase")).to eq([[3, undefined]])
      expect(reports("$_ = nil\nputs(class Foo; $_ = 'b'; end)\n$_.upcase")).to eq([[3, undefined]])
    end
  end

  it "carries a global Ruby declares, and ends a guard's narrowing of its other name" do
    expect(dumps("require 'stringio'\nclass Foo; $stdout = StringIO.new; end\ndump_type($stdout)")).to eq(["StringIO"])
    source = "require 'stringio'\nif $>.is_a?(StringIO)\n  class Foo; $stdout = STDERR; end\n  dump_type($>)\nend"
    expect(dumps(source)).to eq(dumps(source.sub("class Foo; $stdout = STDERR; end", "$stdout = STDERR")))
  end

  # The body binds the outer value only to compute what it leaves: nothing new is reported in it.
  describe "a read in the body" do
    it "reports nothing over the value from before the body" do
      expect(reports("$x = nil\nclass Foo\n  $x + 1\n  puts 1 if $x\n  $x = 2\nend")).to eq([])
    end

    it "reports over a value the body wrote, and past the body over one it kept" do
      expect(reports("$x = 1\nclass Foo\n  $x = nil\n  $x + 1\nend")).to eq([[4, undefined]])
      source = "$x = nil\nclass Foo; $x = nil if ARGV.empty?; $y = $x; end\n$x + 1\n$y + 1"
      expect(reports(source)).to eq([[3, undefined], [4, undefined]])
    end

    it "reports nothing in a nested body over the value from before both" do
      source = "$x = nil\nclass Foo\n  class Bar; $x = nil if ARGV.empty?; end\n  $x + 1\n  $x = 2\nend"
      expect(reports(source)).to eq([])
    end

    # Ruby prints 6: the method runs after the last write.
    it "reads a global untyped in a block that runs after the body" do
      expect(reports("$x = nil\nclass Foo\n  define_method(:go) { $x + 1 }\n  $x = 5\nend\nFoo.new.go")).to eq([])
      source = "$on = false\nclass Foo\n  GO = -> { $on ? 1 : nil }\n  def self.on! = $on = true\nend\n" \
               "Foo.on!\nFoo::GO.call + 1"
      expect(reports(source)).to eq([])
      expect(dumps("$x = nil\nclass Foo\n  dump_type([1].map { $x })\n  $x = 5\nend")).to eq(["[nil]"])
      expect(dumps("$x = nil\nclass Foo\n  -> { dump_type($x) }\n  $x = 5\nend")).to eq(["Dynamic[top]"])
    end
  end

  # What a body that does not change the global hands back, and what marks and records go with one it may have changed:
  # each program reads as it does with the class body's code in its place.
  {
    "a write that never runs, over a seed Ruby's signature declares" =>
      ["def cap = $stderr = StringIO.new\n", "$stderr = StringIO.new if false", "$stderr.string"],
    "a write that never runs, over a doubtful value" =>
      ["class C; attr_accessor :n; end\nc = C.new\nc.n = 0\n$x = nil\nc.n += ($x = 5)\n", "$x = 1 if false", "$x + 1"],
    "a write over a doubtful value" =>
      ["class C; attr_accessor :n; end\nc = C.new\nc.n = 0\n$x = 1\nc.n += ($x = 5)\n", "$x = nil", "$x + 1"],
    "a write past a loop that writes the global" =>
      ["$x = 1\nwhile ARGV.shift; $x = 's'; end\n", "$x = nil", "$x + 1"],
    "a call that may rebind a narrowed global" =>
      ["$x = ARGV.empty? ? 1 : nil\nexit unless $x\n", "unseen_code; $x = 2 if ARGV.size > 1", "dump_type($x)"],
    "the value a guard proved, written again" =>
      ["$x = ARGV.empty? ? 1 : nil\nexit if $x\n", "$x = nil", "unseen_code; dump_type($x)"],
    "a write of a global nothing binds" => ["", "($x, y = 5, 2) if ARGV.empty?", "dump_type($x)"]
  }.each do |label, (before, body, after)|
    it "reads past #{label} as past the same code outside a class" do
      seen = lambda do |code|
        diagnostics("#{before}#{code}\n#{after}").reject { |d| d.rule == "call.unresolved-toplevel" }
                                                 .map { |d| [d.line, d.rule, d.message] }
      end
      expect(seen.call("class Foo; #{body}; end")).to eq(seen.call(body))
    end
  end

  it "keeps the narrowing of `$>` past a body that writes no stream, though a method writes `$stdout`" do
    source = "def cap = $stdout = Object.new\n$stdout = Object.new\n" \
             "if $>.is_a?(File)\n  class Foo; ARGV.size; end\n  dump_type($>)\nend"
    expect(dumps(source)).to eq(["File"])
  end

  it "keeps the mark of a seed Ruby's signature declares past a write that never runs" do
    root = Prism.parse("class Foo; $stderr = 1 if false; end").value
    scope = Rigor::Scope.empty(environment: Rigor::Environment.default)
                        .seed_declaration_sourced_global(:$stderr, Rigor::Type::Combinator.nominal_of("IO"))
    after = Rigor::Inference::StatementEvaluator.new(scope: scope).evaluate(root).last
    expect(after.declaration_sourced?(:global, :$stderr)).to be(true)
  end

  it "counts a write in a class in a loop's condition once a pass, and none of an instance variable there" do
    source = "$k = 0\n@k = 0\nj = 0\nwhile (class Foo; $k += 1; @k = 1; end; j < 3)\n  j += 1\nend\n" \
             "dump_type($k)\ndump_type(@k)"
    expect(dumps(source)).to eq(%w[Integer 0])
  end

  it "counts no write in a `def` or `defined?`, and none of `$_`, as one a raise in the body leaves" do
    ["def a; $x = 5; end", "defined?($x = 5)"].each do |body|
      expect(reports("$x = nil\nbegin\n  class Foo; #{body}; end\nrescue\n  $x + 1\nend")).to eq([[5, undefined]])
    end
    expect(reports("$_ = nil\nbegin\n  class Foo; $_ = 'b'; end\nrescue\n  $_.upcase\nend")).to eq([[5, undefined]])
  end

  it "ends a narrowing only for the global a class in a condition writes" do
    nilable = "ARGV.empty? ? 1 : nil"
    source = "$x = #{nilable}\nif $x && (class Foo; $x = nil; 1; end)\n  dump_type($x)\nend"
    expect(dumps(source)).to eq(["nil"])
    source = "@x = #{nilable}\nif @x && (class Foo; @x = nil; 1; end)\n  dump_type(@x)\nend"
    expect(dumps(source)).to eq(["1"])
  end

  it "reads a global a class in a loop writes as the same write in the loop" do
    source = "$x = nil\ni = 0\nwhile i < 2\n  $x + 1 if i > 0\n  class Foo; $x = 5; end\n  i += 1\nend\n$x.succ"
    expect(reports(source)).to eq([])
  end
end
