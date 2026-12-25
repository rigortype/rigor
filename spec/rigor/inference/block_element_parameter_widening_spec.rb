# frozen_string_literal: true

require "spec_helper"

# Issue #4226 — a block call that mutates an index or a memo kept the receiver's elements from reading as their
# literals: `@ops.each_with_object({}) { |op, h| h[op] = BOTH[op].upcase }` turned `Array[:add | :sub]` into
# `Array[Symbol]`, and the next block's lookup keyed by the element reported `call.possible-nil-receiver` on correct
# code. The receiver is left alone only where the mutation can reach neither it nor its elements: an index, or the
# memo of a closed block. A "still widens" example either changes the receiver in Ruby or, marked conservative, is a
# block the rule does not read as closed.
RSpec.describe "receiver widening by a block's parameters", type: :runner do
  def diagnostics(source, sig: {})
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig).diagnostics
  end

  def dumped_types(source, sig: {})
    diagnostics(source, sig: sig).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  # `body` run in a method after `@ops` is built from the arguments, then `dump_type(@ops)`.
  def ops_after(body, prelude: "")
    dumped_types(<<~RUBY)
      #{prelude}
      class P
        BOTH = { add: "plus", sub: "minus" }.freeze
        NESTED = [[:add]].freeze

        def initialize
          @ops = ARGV.map { |s| s == "+" ? :add : :sub }
        end

        def current = @ops

        def run
          #{body}
          dump_type(@ops)
        end
      end
    RUBY
  end

  # The rules that fire on `puts "grew" if @ops.size > 2` after `body` has grown `@ops` past its two literals: a
  # kept literal shape calls the condition always falsey.
  def grown_rules(body)
    diagnostics(<<~RUBY).map(&:rule).grep(/always-truthy|possible-nil/)
      class P
        attr_reader :ops

        def run
          @ops = [:add, :sub]
          #{body}
          puts "grew" if @ops.size > 2
        end
      end
    RUBY
  end

  def local_after(source)
    dumped_types("#{source}\ndump_type(xs)\n")
  end

  let(:precise) { ["Array[:add | :sub]"] }
  let(:widened_ops) { ["Array[Symbol]"] }

  it "stays silent on the lookup the issue reported" do
    rules = diagnostics(<<~RUBY).map(&:rule)
      class P3
        BOTH = { add: "plus", sub: "minus" }.freeze
        def initialize
          @ops = ARGV.map { |s| s == "+" ? :add : :sub }
        end

        def run
          @ops.each_with_object({}) { |op, h| h[op] = BOTH[op].upcase }
          @ops.reverse_each { |op| l = BOTH[op]; l.upcase }
        end
      end
    RUBY
    expect(rules).not_to include("call.possible-nil-receiver")
  end

  {
    "a Hash memo storing a looked-up value" => "@ops.each_with_object({}) { |op, h| h[op] = BOTH[op].upcase }",
    "a memo pushed into" => "@ops.each_with_object([]) { |op, acc| acc.push(op) }",
    "a chain on the memo" => "@ops.each_with_object([]) { |op, acc| acc << op << op.to_s }",
    "an enumerator memo" => "@ops.each.with_object([]) { |op, acc| acc << op }",
    "an inject memo" => "@ops.inject([]) { |acc, op| acc << op }",
    "a reduce memo" => "@ops.reduce([]) { |acc, op| acc << op }",
    "an inject memo answered by next" => "@ops.inject([]) { |acc, op| next acc if op == :add; acc << op }",
    "an inject block with a branch answering a new Array" =>
      "@ops.inject([]) { |acc, op| op == :add ? acc << op : [] }",
    "a Set memo" => "@ops.each_with_object(Set.new) { |op, acc| acc.add(op) }",
    "a new Array memo" => "@ops.each_with_object(Array.new) { |op, acc| acc << op }",
    "a new Hash memo" => "@ops.each_with_object(Hash.new) { |op, h| h.store(op, 1) }",
    "a String memo" => "@ops.each_with_object(\"\") { |op, acc| acc << op.to_s }",
    "a new String memo" => "@ops.each_with_object(String.new) { |op, acc| acc << op.to_s }",
    "a guarded store" => "@ops.each_with_object([]) { |op, acc| acc << op unless op == :sub || !op }",
    "a block local" => "@ops.each_with_object([]) { |op, acc| name = op.to_s; name = \"-\" if op; acc << name }",
    "an interpolated String" => "@ops.each_with_object([]) { |op, acc| acc << \"<\#{op}>\" }",
    "a nested block" => "@ops.each_with_object([]) { |op, acc| [1, 2].each { |i| acc << op }; next }",
    "keyword arguments" => "@ops.each_with_object({}) { |op, h| h.merge!(last: op) }",
    "values of numeric and String ranges" =>
      "@ops.each_with_object([]) { |op, acc| acc << ARGV.size; acc << ARGV.size.to_f; acc << ARGV.join.upcase }",
    "a Range and a Hash of numbers" => "@ops.each_with_object({}) { |op, h| h[op] = (1..op.to_s.length) }",
    "an index" => "@ops.each_with_index { |op, i| i.to_s << \"x\" }",
    "an index chain with an integer argument" => "@ops.each_with_index { |op, i| i.to_s(2) << \"x\" }",
    "an enumerator index" => "@ops.each.with_index { |op, i| i.to_s << \"x\" }"
  }.each do |label, body|
    it "keeps the elements under a mutation of #{label}" do
      expect(ops_after(body)).to eq(precise)
    end
  end

  it "keeps a local receiver's elements under a memo and an index" do
    source = "xs = ARGV.map { |s| s == \"+\" ? :add : :sub }\n"
    ["xs.each_with_object([]) { |op, acc| acc << op }", "xs.each_with_index { |op, i| i.to_s << \"x\" }"].each do |body|
      expect(local_after(source + body)).to eq(precise)
    end
  end

  # Each of these grows `@ops` in Ruby: the memo comes to hold it, or the block names it.
  {
    "an alias of another static type is stored" =>
      "@same = @ops; @ops.each_with_object([]) { |op, acc| acc << @same; acc.last << :x if acc.last.size < 4 }",
    "a narrowed alias is stored" =>
      "a = @ops; return if a.empty?; @ops.each_with_object([]) { |op, acc| acc << a; acc.last << :x " \
      "if acc.last.size < 4 }",
    "a local memo was built holding the receiver" =>
      "out = [@ops]; @ops.each_with_object(out) { |op, acc| acc.first << :x if acc.first.size < 4 }",
    "a local Hash memo defaults to the receiver" =>
      "out = Hash.new(@ops); @ops.each_with_object(out) { |op, acc| acc[op] << :x if acc[op].size < 4 }",
    "a memo stored the receiver before the call" =>
      "out = []; out << @ops; @ops.each_with_object(out) { |op, acc| acc.first << :x if acc.first.size < 4 }",
    "a chained assignment makes the memo the receiver" =>
      "@ops = out = [:add, :sub]; @ops.each_with_object(out) { |op, acc| acc << :x if acc.size < 4 }",
    "a method answering the receiver is stored" =>
      "@ops.each_with_object([]) { |op, acc| acc << ops; acc.last << :x if acc.last.size < 4 }",
    "a method answering the receiver is the result, mutated after the call" =>
      "r = @ops.each_with_object({}) { |op, h| h[op] = ops }; r[:add] << :x",
    "an inject block answers a method's receiver" =>
      "@ops.inject([]) { |acc, op| acc.first << :x if acc.first && acc.first.size < 4; [ops] }",
    "the block rebinds the receiver to the memo" =>
      "@ops.each_with_object([]) { |op, acc| @ops = acc; acc << :x << :y }",
    "the block names the receiver in an or-write" =>
      "@ops.each_with_object([]) { |op, acc| acc << (@ops ||= []); acc.last << :x if acc.last.size < 4 }"
  }.each do |label, body|
    it "still widens when #{label}" do
      expect(grown_rules(body)).to eq([])
    end
  end

  # `@same` holds the receiver, under a type the method that reads it does not know it by.
  it "still widens when an alias set in another method is stored" do
    dumped = dumped_types(<<~RUBY)
      class P
        def initialize
          @ops = ARGV.map { |s| s == "+" ? :add : :sub }
          @same = @ops
        end

        def run
          @ops.each_with_object([]) { |op, acc| acc << @same; acc.last << :x if acc.last.size < 4 }
          dump_type(@ops)
        end
      end
    RUBY
    expect(dumped).not_to eq(precise)
  end

  # Blocks the rule does not read as closed. Most are conservative: Ruby leaves `@ops` alone.
  {
    "it calls a method of self" => "@ops.each_with_object([]) { |op, acc| acc << current }",
    "it calls through self" => "@ops.each_with_object([]) { |op, acc| acc << self.current }",
    "it reads an instance variable" => "@ops.each_with_object([]) { |op, acc| acc << @other.to_s }",
    "it writes an instance variable" => "@ops.each_with_object([]) { |op, acc| @last = op; acc << op }",
    "it writes a global" => "@ops.each_with_object([]) { |op, acc| $last = op; acc << op }",
    "it reads an outer local" => "n = 1; @ops.each_with_object([]) { |op, acc| acc << n }",
    "it writes an outer local" => "n = 1; @ops.each_with_object([]) { |op, acc| n = op; acc << op }",
    "it writes a parameter" => "@ops.each_with_object([]) { |op, acc| op = op.to_s; acc << op }",
    "it sends" => "@ops.each_with_object([]) { |op, acc| acc << op.send(:to_s) }",
    "it evaluates on a value" => "@ops.each_with_object([]) { |op, acc| acc << op.instance_eval(\"1\") }",
    "it passes a block argument" => "@ops.each_with_object([]) { |op, acc| acc << op.then(&:to_s) }",
    "it calls a Dynamic value" => "@ops.each_with_object([]) { |op, acc| acc << Unknown.name_of(op) }",
    "it stores a project object" => "@ops.each_with_object([]) { |op, acc| acc << Object.new }",
    "it stores a value of the receiver's class" => "@ops.each_with_object([]) { |op, acc| acc << [op] }",
    "it stores a constant holding the receiver's class" => "@ops.each_with_object([]) { |op, acc| acc << NESTED }",
    "it stores a container of unknown contents" => "@ops.each_with_object([]) { |op, acc| acc << Set.new }",
    "it mutates a block local" => "@ops.each_with_object([]) { |op, acc| l = \"\"; l << \"x\"; acc << l }",
    "it mutates a literal" => "@ops.each_with_object([]) { |op, acc| [].push(op); acc << op }",
    "it reads through the memo" => "@ops.each_with_object([]) { |op, acc| acc << op unless acc.include?(op) }",
    "it mutates through the memo" => "@ops.each_with_object([]) { |op, acc| acc.last.to_s; acc << op }",
    "it groups through the memo" => "@ops.each_with_object({}) { |op, h| (h[op] ||= []) << op }",
    "it passes the memo on" => "@ops.each_with_object([]) { |op, acc| [].include?(acc); acc << op }",
    "it assigns the memo" => "@ops.each_with_object([]) { |op, acc| t = acc; acc << op }",
    "it puts the memo in a literal" => "@ops.each_with_object([]) { |op, acc| acc << op; [acc] }",
    "a nested parameter has a default" =>
      "@ops.each_with_object([]) { |op, acc| [1].each { |i, j = current| acc << op } }",
    "the block has a form the rule does not list" =>
      "@ops.each_with_object([]) { |op, acc| case op when :add then acc << op end }",
    "the memo is a local" => "out = []; @ops.each_with_object(out) { |op, acc| acc << op }",
    "the memo is not empty" => "@ops.each_with_object([:x]) { |op, acc| acc << op }",
    "the memo Hash is not empty" => "@ops.each_with_object({ a: 1 }) { |op, h| h[op] = 1 }",
    "the memo String is not empty" => "@ops.each_with_object(\"-\") { |op, acc| acc << op.to_s }",
    "the memo has a default" => "@ops.each_with_object(Hash.new(0)) { |op, h| h[op] = 1 }",
    "the memo has a default block" =>
      "@ops.each_with_object(Hash.new { |h, k| h[k] = [] }) { |op, h| h[op] = 1 }",
    "the memo is another class's new" => "@ops.each_with_object(P.new) { |op, acc| acc << op }",
    "an inject block answers another object" => "@ops.inject([]) { |acc, op| acc << op; op.to_s }",
    "an inject block passes another object to next" =>
      "@ops.inject([]) { |acc, op| next op if op == :add; acc << op }",
    "the memo is destructured" => "@ops.each_with_object([]) { |op, (acc, rest)| acc << op }",
    "two parameters share a name" => "@ops.each_with_object([]) { |_, _| _ << \"b\" }",
    "an operand of && reads an instance variable" => "@ops.each_with_object([]) { |op, acc| @on && acc << op }",
    "an operand of || calls self" => "@ops.each_with_object([]) { |op, acc| acc << op || current }",
    "an interpolation calls self" => "@ops.each_with_object([]) { |op, acc| acc << \"\#{current}\" }",
    "an interpolation names a class" => "@ops.each_with_object([]) { |op, acc| acc << \"\#{P}\" }",
    "a local is written with the receiver's class and another" =>
      "@ops.each_with_object([]) { |op, acc| x = [op]; x = op if op; acc << x }",
    "a value may be of the receiver's class" =>
      "@ops.each_with_object([]) { |op, acc| acc << (op == :add ? op : [op]) }",
    "a value is an Array the block computes" => "@ops.each_with_object([]) { |op, acc| acc << op.to_s.chars }",
    "a value is an Array of project objects" =>
      "@ops.each_with_object([]) { |op, acc| acc << ARGV.map { Object.new } }",
    "a keyword value is of the receiver's class" =>
      "@ops.each_with_object({}) { |op, h| h.merge!(last: [op]) }",
    "a nested block writes an instance variable" =>
      "@ops.each_with_object([]) { |op, acc| [1].each { @last = op }; acc << op }",
    "a store is used as a value" => "@ops.each_with_object([]) { |op, acc| [acc << op] }",
    "a call on the memo is a statement" => "@ops.each_with_object([]) { |op, acc| acc << op; acc.size }",
    "a mutator follows a call that leaves the memo" =>
      "@ops.each_with_object({}) { |op, h| h.store(op, op.to_s) << \"x\" }",
    "one side of a union receiver is mutated by the call" =>
      "@ops.each_with_object([]) { |op, acc| (op == :add ? 1 : []) << 2; acc << op }",
    "a core call has an effect" => "@ops.each_with_object([]) { |op, acc| acc << [1, 2].sample }"
  }.each do |label, body|
    it "leaves the block open when #{label}" do
      expect(ops_after(body)).to eq(widened_ops)
    end
  end

  it "still widens when it yields" do
    expect(ops_after("@ops.each_with_object([]) { |op, acc| yield; acc << op }")).not_to eq(precise)
  end

  # A Hash receiver, whose class is not an Array's: what a stored Array holds is read too.
  {
    "an Array of project objects" => "acc << [Object.new]",
    "a Hash of project objects" => "acc << { k: Object.new }",
    "a Hash, the receiver's class" => "acc << { k: 1 }",
    "an Array whose contents are unknown" => "acc << BARE",
    "a tuple holding it" => "acc << [BARE]",
    "a shape holding it" => "acc << { k: BARE }",
    "an Array of project objects by its type" => "acc << OBJECTS"
  }.each do |label, statement|
    it "still widens a Hash receiver when the block stores #{label}" do
      source = "xs = { a: :x, b: :y }\nxs.each_with_object([]) { |(k, v), acc| #{statement} }\ndump_type(xs)\n"
      sig = { "bare.rbs" => "BARE: ::Array\nOBJECTS: ::Array[::Object]\n" }
      expect(dumped_types(source, sig: sig)).to eq(["Hash[Symbol, Symbol]"])
    end
  end

  it "keeps a Hash receiver's values when the block stores an Array of values" do
    expect(local_after("xs = { a: :x, b: :y }\nxs.each_with_object([]) { |(k, v), acc| acc << [k, v] }"))
      .to eq(["{ a: :x, b: :y }"])
  end

  # Element types that are not literals: an Integer or a range of them is as immutable as `1`, a String is not.
  {
    "s.to_i" => "Array[:a | Integer]",
    "ARGV.size" => "Array[:a | non-negative-int]"
  }.each do |other, kept|
    it "keeps the elements where one is #{other}" do
      source = "xs = ARGV.map { |s| s.empty? ? :a : #{other} }\nxs.each_with_object([]) { |x, acc| acc << x }"
      expect(local_after(source)).to eq([kept])
    end
  end

  it "still widens where an element is a String the program may mutate" do
    source = "xs = ARGV.map { |s| s.empty? ? :a : s.dup }\nr = xs.each_with_object([]) { |x, acc| acc << x }\n" \
             "r.first << \"b\""
    expect(local_after(source)).to eq(["Array[String | Symbol]"])
  end

  # Conservative: a receiver bound to either of two shapes keeps both classes out of the memo.
  {
    "a union of shapes" => "xs = ARGV.empty? ? [:a] : [:b, :c]",
    "a refinement" => "xs = ARGV.map { |s| s.empty? ? :a : :b }\nreturn if xs.empty?"
  }.each do |label, setup|
    it "still widens #{label} when the block stores an Array" do
      expect(local_after("#{setup}\nxs.each_with_object([]) { |x, acc| acc << [:k] }")).to eq(["Array[Symbol]"])
    end
  end

  # Conservative: the project answers these core calls, so what they run is unread.
  {
    "a value method the project defines" =>
      ["class Symbol\n  def upcase = self\nend", "acc << op.upcase"],
    "a value method the project refines" =>
      ["module R\n  refine Symbol do\n    def upcase = self\n  end\nend\nusing R", "acc << op.upcase"],
    "a memo mutator the project defines" =>
      ["class Array\n  def <<(item) = push(item)\nend", "acc << op"]
  }.each do |label, (prelude, statement)|
    it "still widens under #{label}" do
      body = "@ops.each_with_object([]) { |op, acc| #{statement} }"
      expect(ops_after(body, prelude: prelude)).to eq(widened_ops)
    end
  end

  {
    "an element is mutated through its parameter" =>
      ["xs = [[\"a\"]]; xs.each_with_object([]) { |x, acc| x << \"y\" }", "Array[Array[String]]"],
    "a String element is mutated through its parameter" =>
      ["xs = [\"a\"]; xs.each_with_object([]) { |s, acc| s << \"b\" }", "Array[String]"],
    "a String element is stored and mutated after the call" =>
      ["xs = [\"a\"]; r = xs.each_with_object([]) { |s, acc| acc << s }; r.first << \"b\"", "Array[String]"],
    "one element of several is mutable" =>
      ["xs = [1, \"a\"]; r = xs.each_with_object([]) { |x, acc| acc << x }; r.last << \"b\"",
       "Array[Integer | String]"],
    "one member of the element union is mutable" =>
      ["xs = ARGV.map { |s| s.empty? ? :a : \"b\" }; r = xs.each_with_object([]) { |x, acc| acc << x }; " \
       "r.first << \"c\"", "Array[String | Symbol]"],
    "a Hash value is mutable" =>
      ["xs = { k: \"a\" }; r = xs.each_with_object([]) { |(k, v), acc| acc << v }; r.first << \"b\"",
       "Hash[Symbol, String]"],
    "the index slot holds an element under a repeated name" =>
      ["xs = [\"a\"]; xs.each_with_index { |_, _| _ << \"b\" }", "Array[String]"],
    "the index is mutated under a repeated name" =>
      ["xs = [\"a\"]; xs.each.with_index { |_, _| _ << \"b\" }", "Array[String]"],
    "the element of each_with_index is mutated" =>
      ["xs = [\"a\"]; xs.each_with_index { |y, i| y << \"b\" }", "Array[String]"],
    "a block on the index answers an element" =>
      ["xs = [\"a\"]; xs.each_with_index { |x, i| i.then { x } << \"b\" }", "Array[String]"],
    "a call on the index is handed an element" =>
      ["xs = [\"a\"]; xs.each_with_index { |x, i| [x].fetch(i) << \"b\"; i.then(x) << \"c\" }", "Array[String]"],
    "an index parameter is rebound to an element" =>
      ["xs = [\"a\"]; xs.each_with_index { |x, i| i = x; i << \"b\" }", "Array[String]"]
  }.each do |label, (body, widened)|
    it "still widens the outer collection when #{label}" do
      expect(local_after(body)).to eq([widened])
    end
  end

  # Guard: the mutation is on the receiver itself, which the straight-line widening handles.
  it "still widens a receiver the block mutates by name" do
    expect(local_after("xs = [1, 2]\nxs.each_with_index { |x, i| xs << x if xs.size < 4 }")).to eq(["Array[1 | 2]"])
  end

  # Conservative: what a non-core `each_with_object` yields is its own business.
  it "still widens under a non-core each_with_object" do
    sig = { "pairs.rbs" => <<~RBS }
      class Pairs[E]
        def self.build: () -> Pairs[:a]
        def each_with_object: [M] (M) { (E, M) -> void } -> M
      end
    RBS
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(["Pairs[Symbol]"])
      pairs = Pairs.build
      pairs.each_with_object([]) { |a, acc| acc << a }
      dump_type(pairs)
    RUBY
  end

  it "still widens under a non-core each_with_index that yields elements in the second slot" do
    sig = { "pairs.rbs" => <<~RBS }
      class Pairs[E]
        def self.build: () -> Pairs[[String]]
        def each_with_index: () { (E, E) -> void } -> self
      end
    RBS
    expect(dumped_types(<<~RUBY, sig: sig)).to eq(["Pairs[Array[String]]"])
      pairs = Pairs.build
      pairs.each_with_index { |a, b| b << "x" }
      dump_type(pairs)
    RUBY
  end
end
