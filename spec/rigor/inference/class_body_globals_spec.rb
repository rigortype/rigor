# frozen_string_literal: true

require "spec_helper"

# Issue #4508 — a global written in a `class`, `module` or `class <<` body kept its earlier type after the body. Each
# example asserts what Rigor answers for a program; the rule is in docs/type-specification/global-variables.md.
RSpec.describe Rigor::Inference::ClassBodyGlobals, type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule == "dump.type" }
  end

  # `[line, rule]` of the errors and the condition rules, with the first line of `source` as line 1. A DSL call the
  # program does not define is not counted.
  def reports(source)
    diagnostics(source).select { |d| d.severity == :error || d.rule.start_with?("flow.always", "flow.unreach") }
                       .reject { |d| d.rule == "call.unresolved-toplevel" }.map { |d| [d.line - 2, d.rule] }
  end

  let(:undefined) { "call.undefined-method" }
  let(:untyped) { "Dynamic[top]" }

  {
    "a class" => "class Foo; $x = 5; end",
    "a module" => "module Foo; $x = 5; end",
    "`class << self`" => "class << self; $x = 5; end",
    "`class <<` another object" => "class << Object.new; $x = 5; end",
    "a class whose header names nothing" => "class Object.new::Foo; $x = 5; end",
    "a class that is a value" => "v = class Foo; $x = 5; end",
    "a class that is an argument" => "puts(class Foo; $x = 5; end)",
    "a class that is an element" => "[1, class Foo; $x = 5; end]",
    "a body that wrote it under a condition first" => "class Foo; $x = 's' if ARGV.empty?; $x = 5; end"
  }.each do |place, code|
    it "binds a global assigned in #{place} past the body" do
      source = "$x = nil\n#{code}\n$x + 1\ndump_type($x)"
      expect([reports(source), dumps(source).last]).to eq([[], "5"])
    end
  end

  it "reports on a global the body sets to nil" do
    expect(reports("$x = 3\nclass Foo; $x = nil; end\n$x + 1")).to eq([[3, undefined]])
  end

  # `class self::X` in a block names nothing Rigor can name. Ruby prints 6.
  it "binds a global assigned in an unnameable class in a block past the body" do
    source = "$x = nil\nREG = [Class.new]\nREG.first.class_eval do\n  class self::X; $x = 5; end\n  p $x + 1\nend"
    expect(reports(source)).to eq([])
  end

  # A loop's own pass may have left the value a condition past it reads, which the loop's mark says.
  {
    "`until` with a modifier" =>
      ["$r = ARGV.size", "$r = 0; $r += 1 until $r >= 3", "puts 1 if $r >= 3"],
    "`while`" => ["$r = ARGV.size", "$r = 0; while $r < 3; $r += 1; end", "puts 1 if $r < 3"],
    "`while` with a modifier" => ["$r = ARGV.size", "$r = 1; $r *= 2 while $r < 50", "puts 1 if $r > 10"]
  }.each do |form, (before, body, after)|
    it "keeps the mark #{form} in the body leaves on a global, in a body around it too" do
      expect(reports("#{before}\nclass Net; #{body}; end\n#{after}")).to eq([])
      expect(reports("#{before}\nclass Out\nclass Net; #{body}; end\n#{after}\nend")).to eq([])
    end
  end

  it "reads the value the body assigned after a call of a method that writes the global" do
    expect(reports("def set_x = $x = 5\n$x = 3\nclass Foo; set_x; $x = nil; end\n$x + 1")).to eq([[4, undefined]])
  end

  it "counts the globals of a body alone, each with whether it is assigned" do
    body = Prism.parse("@a = 1; @b[:c] = 1; d = {}; d[:e] = 1; $f = 1; $f << 1; $g << 1").value
    expect(described_class.changes(body)).to eq(:$f => true, :$g => false)
  end

  it "reads a write after the one that surely ran as the same code outside a class does" do
    body = "$x = 1; $x = nil if ARGV.empty?"
    expect(dumps("$x = 's'\nclass Foo; #{body}; end\ndump_type($x)")).to eq(dumps("#{body}\ndump_type($x)"))
  end

  {
    "under `if`" => "$x = 5 if ARGV.empty?",
    "under `case`" => "case ARGV.size when 0 then $x = 5 end",
    "in `while`" => "while ARGV.shift; $x = 5; end",
    "in a `rescue` clause" => "begin; Integer(ARGV.first); rescue ArgumentError; $x = 5; end",
    "under `&&`" => "ARGV.empty? && ($x = 5)",
    "by `||=`" => "$x ||= 5",
    "by `&&=`" => "$x &&= 5",
    "by `+=`" => "$x += 5",
    "by a multiple assignment" => "$x, $y = 5, 2",
    "in a block" => "[1].each { $x = 5 }",
    "in a nested class" => "class Bar; module Baz; $x = 5; end; end",
    "in a class under `if`" => "if ARGV.empty?; class Bar; $x = 5; end; end",
    "past a `raise` a clause of the body rescues" => "raise if ARGV.empty?; $x = 5; rescue StandardError; 1",
    "by a call of a method that writes it" => "set_x"
  }.each do |form, code|
    it "leaves a global untyped past a body that writes it #{form}" do
      source = "def set_x = $x = 5\n$x = nil\nclass Foo; #{code}; end\n$x.succ\ndump_type($x)"
      expect([reports(source), dumps(source)]).to eq([[], [untyped]])
    end
  end

  # A mutator the straight-line walk knows, on the global or on an element read of it.
  {
    "an index store" => ["{}", "$c[:a] = 1", "$c[:a] + 1"],
    "`<<`" => ["[]", "$c << 1", "$c.first + 1"],
    "an index `||=`" => ["{}", "$c[:a] ||= 5", "$c[:a] + 1"],
    "a store into an element" => ["{ a: [] }", "$c[:a] << 1", "$c[:a].first + 1"]
  }.each do |form, (collection, body, read)|
    it "leaves a global untyped past a body that changes its collection by #{form}" do
      expect(reports("$c = #{collection}\nclass Bar; #{body}; end\n#{read}")).to eq([])
    end
  end

  describe "a global the body does not change" do
    it "keeps its binding past an empty body, a read, and a write in a `def` or `defined?`" do
      ["", "def a; $x = 5; end", "$x.to_s", "defined?($x = 5)", "$y = $x; $x == 1"].each do |body|
        expect(reports("$x = nil\nclass Foo; #{body}; end\n$x + 1")).to eq([[3, undefined]])
      end
    end

    it "keeps its narrowing" do
      source = "$x = ARGV.empty? ? 1 : nil\nif $x\n  class Foo; ARGV.size; end\n  dump_type($x)\nend"
      expect(dumps(source)).to eq(["1"])
    end

    it "keeps its binding past a call that reaches no method that writes it" do
      source = "$name = 'x'\n$count = nil\ndef bump = $count = 1\nclass Foo; LABEL = $name.upcase; end\n$count + 1"
      expect(reports(source)).to eq([[5, undefined]])
      source = "$count = nil\ndef bump = $count = 1\nclass Foo; define_method(:a) { 1 }; LATER = -> { bump }\n" \
               "def a = bump\ndefined?(bump); end\n" \
               "$count + 1"
      expect(reports(source)).to eq([[6, undefined]])
    end

    {
      "`attr_accessor`" => "attr_accessor :a",
      "`private`" => "def a = 1; private :a",
      "`include`" => "include Comparable",
      "`extend`" => "extend Comparable",
      "`puts`" => "puts 1",
      "`define_method`" => "define_method(:a) { 1 }",
      "`alias_method`" => "def a = 1; alias_method :b, :a",
      "`module_function`" => "module Bar; module_function; def a = 1; end",
      "`attr_accessor` in `class << self`" => "class << self; attr_accessor :a; end"
    }.each do |form, body|
      it "keeps what a guard proved of it past #{form}, though a method writes it" do
        source = "$conn = ARGV.empty? ? 'c' : nil\ndef reset_conn = $conn = nil\nraise 'no conn' unless $conn\n" \
                 "class Foo; #{body}; end\nc = $conn\nc.upcase\ndump_type(c)"
        expect([reports(source), dumps(source)]).to eq([[], ["\"c\""]])
      end
    end
  end

  it "reads the receiver of a call in the body as the code there does" do
    bodies = ["class Bar; n = 'a'; n.upcase; end", "%w[a].each { |n| n.upcase }", "n = 'a'; n.upcase", "$name.upcase",
              "$h[:a] = 1", "$name = 'a'; $name.upcase", "1.times { n = 'a'; n.upcase }"]
    bodies.each do |body|
      source = "def set_x = $x = 5\n$name = 'x'; $h = {}\n$x = nil\nclass Foo; #{body}; end\n$x + 1"
      expect(reports(source)).to eq([[5, undefined]])
    end
  end

  it "follows a call on a global the body may have assigned to any method" do
    source = "def set_x = $x = 5\n$name = 'x'\n$x = nil\n" \
             "class Foo; $name = UNKNOWN if ARGV.empty?; $name << 'a'; end\ndump_type($x)"
    expect(dumps(source)).to eq([untyped])
  end

  # `$d` is dumped first: a later `dump_type`, a call like any other, may run the stored proc.
  it "answers for each global by itself, through one call and through several" do
    source = "KEPT = proc { $d = 1 }\ndef set_a = $a = 5\ndef set_b = $b = set_a\n" \
             "$a = nil\n$b = nil\n$c = nil\n$d = nil\ndef set_c = $c = 1\nclass Foo; %s; end\n" \
             "dump_type($d)\ndump_type($a)\ndump_type($b)\ndump_type($c)"
    { "set_a" => [untyped, untyped, "nil", "nil"], "set_b" => [untyped, untyped, untyped, "nil"],
      "set_a; set_c" => [untyped, untyped, "nil", untyped], "send(ARGV.join)" => [untyped] * 4,
      "$c.nil?" => %w[nil nil nil nil] }.each { |body, types| expect(dumps(format(source, body))).to eq(types) }
  end

  # No `def` table places the write in the block, so a method name reaches it nowhere; a proc's call may run it.
  # Ruby prints 2 and 3.
  it "leaves both globals one method writes untyped past a call of it, in a body or outside one" do
    setup = "def both = ($a = 1; $b = 2)\n$a = nil\n$b = nil\n"
    found = ["both", "class Foo; both; end"].map { |call| reports("#{setup}#{call}\np $a + 1\np $b + 1") }
    expect(found).to eq([[], []])
  end

  it "reaches a write in a block at the top level through a proc's call alone" do
    source = "$a = nil\n[1].each { $a = 1 } if ARGV.any?\n$a = nil\nblk = proc { 1 }\n%s\ndump_type($a)"
    { "class Foo; send(ARGV.join); end" => ["nil"], "class << blk; send(ARGV.join); end" => ["nil"],
      "class Foo; b = proc { 1 }; b.call; end" => [untyped],
      "class Foo; b = proc { 1 }; [1].each(&b); end" => [untyped] }.each do |body, types|
      expect(dumps(format(source, body))).to eq(types)
    end
  end

  it "follows a call in a nested body, and one on a receiver nothing types" do
    prologue = "def set_x = $x = 5\n$x = nil\n"
    ["class << self; puts set_x; end", "ARGV.frozen?.then { |a| UNKNOWN.run(a) }"].each do |body|
      expect(dumps("#{prologue}class Foo; #{body}; end\ndump_type($x)")).to eq([untyped])
    end
  end

  # The body's own scope binds no global from outside, so nothing in it is read, or reported, otherwise than before.
  describe "a read in the body" do
    it "is untyped before the body writes the global, in a block that runs later too" do
      expect(dumps("$x = nil\nclass Foo\n  dump_type($x)\n  $x = 2\nend")).to eq([untyped])
      source = "$x = nil\nclass Foo\n  $x = nil if ARGV.size > 3\n  has_many :a, -> { [$x].first.upcase }\nend\n" \
               "$x = 's'"
      expect(reports(source)).to eq([])
    end

    it "is untyped in a module with a method that writes it" do
      source = "$primary = Object.new\n$replica = Object.new\nmodule Conn2\n  def self.close_all!\n    " \
               "$primary = nil\n    $replica = nil\n  end\n  [$primary, $replica].each { |c| c.ping }\nend"
      expect(reports(source)).to eq([])
    end
  end

  it "leaves a global the body changes untyped in the clause that rescues a raise in the body" do
    source = "$x = nil\nbegin\n  class Foo; $x = 5; raise; end\nrescue StandardError\n  $x + 1\n  dump_type($x)\nend"
    expect([reports(source), dumps(source)]).to eq([[], [untyped]])
  end

  it "leaves a write in a block, and a class body in one, to the rules for blocks" do
    plain = reports("$x = nil\n1.then { $x = 5 }\n$x + 1")
    expect(reports("$x = nil\nClass.new { $x = 5 }\n$x + 1")).to eq(plain)
    expect(reports("$x = nil\n1.then { class << self; $x = 5; end }\n$x + 1")).to eq(plain)
  end

  it "reads a global a class in a loop writes as the same write in the loop" do
    source = "$x = nil\ni = 0\nwhile i < 2\n  $x + 1 if i > 0\n  class Foo; $x = 5; end\n  i += 1\nend\n$x.succ"
    expect(reports(source)).to eq([])
  end

  it "keeps the outer local, instance variable and class variable of the same spelling" do
    source = "x = 1\n@x = 1\n$x = nil\nclass Foo; x = nil; @x = nil; $x = 5; end\nx + 1\n@x + 1\n$x + 1"
    expect(reports(source)).to eq([])
    expect(reports("x = nil\n@x = nil\nclass Foo; x = 1; @x = 1; end\nx + 1\n@x + 1"))
      .to eq([[4, undefined], [5, undefined]])
    expect(reports("class K\n  @@x = 1\n  class Foo; @@x = nil; end\n  @@x + 1\nend")).to eq([])
  end

  describe "the globals of the frame" do
    # Ruby prints `b`: the match in the body sets the `$~` of the body's own frame.
    it "keeps the match globals across the body" do
      source = "if 'abc' =~ /(b)/\n  class Foo; 'zzz' =~ /(q)/; end\n  dump_type($1)\nend"
      expect(dumps(source)).to eq(["String"])
    end

    it "keeps `$_` and `$~` across a body that writes them" do
      expect(reports("$_ = 'a'\nclass Foo; $_ = nil; end\n$_.upcase")).to eq([])
      expect(reports("$_ = nil\nclass Foo; $_ = 'b'; end\n$_.upcase")).to eq([[3, undefined]])
      expect(reports("$_ = nil\nclass Foo; $_ << 'x'; end\n$_.upcase")).to eq([[3, undefined]])
      plain = dumps("$~ = nil\ndump_type($~)")
      expect(dumps("$~ = nil\nclass Foo; $~ = 'b'.match(/b/); end\ndump_type($~)")).to eq(plain)
    end
  end

  it "ends a guard's narrowing of a stream's other name" do
    source = "if File === $>\n  class Foo; $stdout = STDERR; end\n  dump_type($>)\nend"
    expect(dumps(source)).to eq(dumps(source.sub("class Foo; $stdout = STDERR; end", "$stdout = STDERR")))
  end

  # What a binding the body made carries out with it: each program reads as it does with the body's code in its place.
  {
    "a doubtful value" =>
      ["class C; attr_accessor :n; end\nc = C.new\nc.n = 0\n", "$x = nil; c = C.new; c.n += ($x = nil; 1)", "$x + 1"],
    "a narrowed value a call may rebind" =>
      ["", "$x = ARGV.empty? ? 1 : nil; raise unless $x", "unseen_code; dump_type($x)"]
  }.each do |label, (before, body, after)|
    it "reads #{label} past the body as past the same code outside a class" do
      seen = ->(code) { [reports("#{before}#{code}\n#{after}"), dumps("#{before}#{code}\n#{after}")] }
      expect(seen.call("class Foo; #{body}; end")).to eq(seen.call(body))
    end
  end

  it "ends the narrowing of a global a class in a condition writes" do
    nilable = "ARGV.empty? ? 1 : nil"
    source = "$x = #{nilable}\nif $x && (class Foo; $x = 's'; 1; end)\n  $x.upcase\nend"
    expect(reports(source)).to eq([])
  end
end
