# frozen_string_literal: true

require "spec_helper"

# Issue #4226 — `l = MAP[op]` for each element of an array whose elements the file shows to be keys of `MAP`: a `nil`
# in `l` that no element gives is not reported. The issue met it where a block that mutates its memo, its index or a
# value of its own had erased the literals: `ops` reads `Array[Symbol]` where it was `Array[:add | :sub]`. The type
# stays erased.
RSpec.describe "a lookup by an element the file shows to be a key (#4226)", type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def possible_nils(source)
    diagnostics(source).map(&:rule).count("call.possible-nil-receiver")
  end

  def dumped_types(source)
    diagnostics(source).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  let(:tables) { <<~RUBY }
    BOTH = { add: "plus", sub: "minus" }.freeze
    HALF = { add: "plus" }.freeze
    SOME = { add: "plus", sub: nil }.freeze
    TEXT = { "a" => "plus", "b" => "minus" }.freeze
  RUBY

  # `ERASE` and `LOOKUP` in a body stand for a block that erases the literals, and for a later lookup by element.
  def expand(body)
    body.gsub("ERASE", "ops.each_with_object([]) { |op, acc| acc << op }")
        .gsub("LOOKUP", "ops.each { |op| l = BOTH[op]; l.upcase }")
  end

  # `body` in a method that has the literal elements in the local `ops`.
  def with_local(body, ops: 'ARGV.map { |s| s == "+" ? :add : :sub }', methods: "")
    "#{tables}#{methods}\ndef run\n  ops = #{ops}\n  #{expand(body)}\nend\nrun\n"
  end

  # `body` in a method of a class whose constructor writes `@ops`.
  def with_ivar(body, ops: 'ARGV.map { |s| s == "+" ? :add : :sub }', methods: "")
    <<~RUBY
      #{tables}
      class P
        def initialize
          @ops = #{ops}
        end

        #{methods}
        def run
          #{expand(body).gsub(/(?<![@.\w])ops\b/, '@ops')}
        end
      end
    RUBY
  end

  it "reports nothing on the issue's program" do
    body = <<~RUBY
      @ops.each_with_object([]) { |op, acc| l = BOTH[op]; acc << l.upcase }
      @ops.reverse_each { |op| l = BOTH[op]; l.upcase }
    RUBY
    expect(possible_nils(with_ivar(body))).to eq(0)
  end

  it "reports nothing where no block erased the elements" do
    expect(possible_nils(with_local("LOOKUP"))).to eq(0)
  end

  it "keeps the erased type, of the array and of the lookup" do
    body = "ERASE; dump_type(ops); ops.each { |op| dump_type(op); dump_type(BOTH[op]) }"
    expect(dumped_types(with_local(body))).to eq(["Array[Symbol]", "Symbol", '"minus" | "plus" | nil'])
  end

  {
    "a memo" => "ERASE",
    "a memo held by a local" => "out = []; ops.each_with_object(out) { |op, acc| acc << op }",
    "a memo's slot" => "ops.each_with_object({}) { |op, h| (h[op] ||= []) << 1 }",
    "an `inject` memo" => "ops.inject([]) { |acc, op| acc << op }",
    "a String made of the index" => "ops.each_with_index { |op, i| i.to_s << \"x\" }",
    "a String made of an element" => "ops.reverse_each { |op| op.to_s.dup << \"x\" }"
  }.each do |label, mutation|
    it "reports nothing after a block that mutates #{label}" do
      expect(possible_nils(with_local("#{mutation}; LOOKUP"))).to eq(0)
      expect(possible_nils(with_ivar("#{mutation}; LOOKUP"))).to eq(0)
    end
  end

  {
    "beside a memo" => "ops.each_with_object([]) { |op, acc| l = BOTH[op]; acc << l.upcase }",
    "beside an `inject` memo" => "ops.inject(\"\") { |acc, op| l = BOTH[op]; acc + l.upcase }",
    "in a nested block" => "ops.each { |op| l = BOTH[op]; 1.times { l.upcase } }",
    "in a loop" => "2.times { LOOKUP; 1 }",
    "in a branch" => "if ARGV.any? then LOOKUP end",
    "that is not the last statement of a block" => "[1].map { LOOKUP; 1 }",
    "after other reads of the array" => "puts ops.size, ops.first, ops.map(&:to_s).join; LOOKUP"
  }.each do |label, body|
    it "reports nothing on a lookup #{label}" do
      expect(possible_nils(with_local("ERASE; #{body}"))).to eq(0)
    end
  end

  it "reports nothing where the array was frozen, or is an array literal" do
    ["%i[add sub].freeze", "[:add, :sub]"].each do |ops|
      expect(possible_nils(with_local("ERASE; LOOKUP", ops: ops))).to eq(0)
    end
  end

  it "reports nothing on an instance variable with a reader the file only reads through" do
    expect(possible_nils(with_ivar("ERASE; puts ops.size; LOOKUP", methods: "attr_reader :ops"))).to eq(0)
  end

  # Ruby raises on each of these for some element or input.
  {
    "a key the Hash lacks for one element" => "ops.each { |op| l = HALF[op]; l.upcase }",
    "a key whose value is `nil`" => "ops.each { |op| l = SOME[op]; l.upcase }",
    "another method of the Hash" => "ops.each { |op| l = BOTH.key(op); l.upcase }",
    "a lookup that may not run" => "ops.each { |op| l = BOTH[op] if op == :add; l.upcase }",
    "a lookup a `when` list may skip" =>
      "ops.each { |op| case op when :add, l = BOTH[op] then l.upcase end }",
    "a local written again" => "ops.each { |op| l = BOTH[op]; l = nil if ARGV.any?; l.upcase }",
    "a local a multiple assignment writes again" =>
      "ops.each { |op| l = BOTH[op]; l, _n = nil, 1 if ARGV.any?; l.upcase }",
    "a local a block writes again" => "ops.each { |op| l = BOTH[op]; 1.times { l = nil if ARGV.any? }; l.upcase }",
    "a key from an open source" => "k = $stdin.gets.to_sym; l = BOTH[k]; l.upcase",
    "a parameter rebound to an open key" => "ops.each { |op| op = $stdin.gets.to_sym; l = BOTH[op]; l.upcase }",
    "an optional parameter rebound to an open key" =>
      "ops.inject { |_acc, op = 1| op = $stdin.gets.to_sym; l = BOTH[op]; l.upcase }",
    "a local of a block without parameters" => "ops.each { op = $stdin.gets.to_sym; l = BOTH[op]; l.upcase }",
    "a parameter that is not the element" => "ops.each_with_index { |_op, i| l = BOTH[i]; l.upcase }",
    "a memo, read as `it`" => "ops.inject($stdin.gets.to_sym) { l = BOTH[it]; l.upcase; it }",
    "a slice" => "ops.each_slice(1) { |slice| l = BOTH[slice]; l.upcase }",
    "an index" => "ops.each_index { |i| l = BOTH[i]; l.upcase }",
    "an element of an array with no name" => "[$stdin.gets.to_sym].each { |op| l = BOTH[op]; l.upcase }",
    "a Hash another name changes" =>
      "map = { add: \"plus\", sub: \"minus\" }; b = map; ops.each { |op| l = map[op]; l.upcase; b.delete(op) }"
  }.each do |label, body|
    it "still reports #{label}" do
      expect(possible_nils(with_local("ERASE; #{body}"))).to eq(1)
    end
  end

  {
    "pushes to it" => "ops << $stdin.gets.to_sym",
    "stores to a slot of it" => "ops[0] = $stdin.gets.to_sym",
    "sends it a call the table has no row for" => "ops.public_send(:<<, $stdin.gets.to_sym)",
    "names it a second time" => "b = ops; b << $stdin.gets.to_sym",
    "is handed it" => "ops.tap { |o| o << $stdin.gets.to_sym }",
    "is handed it as `self`" => "ops.instance_exec(1) { |_| self << $stdin.gets.to_sym }",
    "calls a mutator on an iterator's answer" => "ops.each { |op| op }.push($stdin.gets.to_sym)",
    "holds an iterator's answer" => "b = (ops.each { |op| op }); b << $stdin.gets.to_sym",
    "holds a block's answer" => "b = [1].map { ops.each { |op| op } }; b.first << $stdin.gets.to_sym",
    "iterates an Enumerator of it" => "ops.to_enum.each { |op| op }.push($stdin.gets.to_sym)",
    "takes an Enumerator that keeps it" => "b = ops.slice_when { |x, y| x != y }; puts b.size",
    "takes an Enumerator of it" => "ops.each.each { |op| op }.push($stdin.gets.to_sym)",
    "gives it a method of its own" => "def ops.each(&) = [$stdin.gets.to_sym].each(&)",
    "answers it from a branch" => "b = (ops.each { |op| op } if ARGV.any?); b << $stdin.gets.to_sym if b",
    "reaches it by name" => "eval(\"ops\") << $stdin.gets.to_sym",
    "may reach it through its binding" => "b = binding; puts b.irb"
  }.each do |label, body|
    it "still reports where the method #{label}" do
      expect(possible_nils(with_local("ERASE; #{body}; LOOKUP"))).to eq(1)
      expect(possible_nils(with_ivar("ERASE; #{body}; LOOKUP"))).to eq(1)
    end
  end

  it "still reports where the array is its own memo" do
    body = "ops.each_with_object(ops) { |op, acc| acc << :mul if acc.size < 3 }; LOOKUP"
    expect(possible_nils(with_local(body))).to eq(1)
  end

  # `LIST` or `list` still names the array, so a push to it changes `ops`.
  {
    "a local" => ["list = [:add, :sub]", "list"],
    "a constant" => %w[LIST LIST],
    "a constant's mutator" => ["LIST.push(:sub)", "LIST"],
    "a slot of a constant" => ["LISTS.first", "LISTS.first"],
    "a method" => %w[load_ops load_ops]
  }.each do |label, (value, name)|
    it "still reports where the array comes from #{label}" do
      held = "LIST = [:add, :sub]\nLISTS = [[:add, :sub]]\ndef load_ops = LIST"
      source = with_local("ERASE; #{name} << $stdin.gets.to_sym; LOOKUP", ops: value, methods: held)
      expect(possible_nils(source)).to eq(1)
    end
  end

  it "answers for each array on its own" do
    other = "more = [:add, :sub]; more.each { |op| more.size.to_s << 'x' }; more << $stdin.gets.to_sym"
    expect(possible_nils(with_local("ERASE; #{other}; LOOKUP; more.each { |op| l = BOTH[op]; l.upcase }"))).to eq(1)
    expect(possible_nils(with_local("ERASE; #{other}; more.each { |op| l = BOTH[op]; l.upcase }; LOOKUP"))).to eq(1)
  end

  it "still reports where the array comes from a local" do
    { "list.to_a" => "list", "lists.first" => "lists.first", "[list].first" => "list" }.each do |value, name|
      source = with_local("ERASE; #{name} << $stdin.gets.to_sym; LOOKUP", ops: value)
      held = "list = [:add, :sub]; lists = [[:add, :sub]]; ops = "
      expect(possible_nils(source.sub("ops = ", held))).to eq(1)
    end
  end

  it "still reports where the array is written again" do
    expect(possible_nils(with_local("ERASE; ops = [$stdin.gets.to_sym]; LOOKUP"))).to eq(1)
    ["@ops = %s", "@ops, _ = %s, 1"].each do |write|
      body = "#{format(write, '[:add, :sub]')}; ERASE; #{format(write, '[$stdin.gets.to_sym]')}; LOOKUP"
      expect(possible_nils(with_ivar(body))).to eq(1)
    end
  end

  {
    "pushes to it" => "def fill = @ops << $stdin.gets.to_sym",
    "pushes to its reader" => "attr_reader :ops\ndef fill = ops.push($stdin.gets.to_sym)",
    "has a writer for it" => "attr_accessor :ops",
    "writes other literals to it" => "def size = @ops.size\ndef reset = @ops = [:mul]",
    "reads it by name" => "def fill = instance_variable_get(:@ops) << $stdin.gets.to_sym"
  }.each do |label, methods|
    it "still reports where another method #{label}" do
      expect(possible_nils(with_ivar("ERASE; LOOKUP", methods: methods))).to eq(1)
    end
  end

  it "reads the array where the method that iterates it starts, not where another method does" do
    source = with_ivar("ERASE; LOOKUP", methods: "def reset = @ops = [:mul]")
    expect(possible_nils(source.sub("def initialize", "def initialize(*)\n@ops = [:add]\n@ops.size"))).to eq(1)
  end

  it "still reports on a lookup in an object that is no Hash literal" do
    table = "class Table\ndef [](key) = key == :add ? \"plus\" : nil\nend\nTABLE = Table.new"
    body = "ERASE; ops.each { |op| l = TABLE[op]; l.upcase }"
    expect(possible_nils(with_local(body, methods: table))).to eq(1)
  end

  it "still reports on elements a block may have changed in place" do
    body = "ERASE; ops.each { |op| op << \"x\" }; ops.each { |op| l = TEXT[op]; l.upcase }"
    expect(possible_nils(with_local(body, ops: 'ARGV.map { |s| s == "+" ? "a" : "b" }'))).to eq(1)
  end

  it "still reports where the elements were open before the block" do
    expect(possible_nils(with_local("ERASE; LOOKUP", ops: "ARGV.map(&:to_sym)"))).to eq(1)
    expect(possible_nils(with_local("ERASE; LOOKUP", ops: "[:add, $stdin.gets.to_sym]"))).to eq(1)
  end

  it "still reports where the receiver is a Hash" do
    body = "ERASE; ops.each { |op| l = BOTH[op]; l.upcase }"
    expect(possible_nils(with_local(body, ops: "ARGV.to_h { |s| [:add, :sub] }"))).to eq(1)
  end

  # The Hash is no proof here: another name can change it, a second write replaces it, or a key or value is not what
  # the lookup finds.
  {
    "a Hash that is not frozen" => ["MAP = { add: \"plus\", sub: \"minus\" }", "b = MAP; b.delete(:sub)"],
    "a Hash that is a copy of a literal" =>
      ["MAP = { add: \"plus\", sub: \"minus\" }.dup", "b = MAP; b.delete(:sub)"],
    "a Hash a method removes keys from" =>
      ["MAP = { add: \"plus\", sub: \"minus\" }\ndef prune(map) = map.delete(:sub)", "prune(MAP)"],
    "a constant written twice" =>
      ["MAP = { add: \"plus\", sub: \"minus\" }.freeze\nObject::MAP = { add: \"plus\" }.freeze", "1"],
    "a constant that is replaced" =>
      ["MAP = { add: \"plus\", sub: \"minus\" }.freeze",
       "Object.__send__(:remove_const, :MAP); Object.const_set(:MAP, {})"],
    "a value a signature calls a String" => ["MAP = { add: \"plus\", sub: ARGV[9] }.freeze", "1"]
  }.each do |label, (constant, change)|
    it "still reports a lookup in #{label}" do
      body = "ERASE; #{change}; ops.each { |op| l = MAP[op]; l.upcase }"
      expect(possible_nils(with_local(body, ops: "[:add, :sub]", methods: constant))).to eq(1)
    end
  end

  # `0 == 0.0`, but a Hash finds a key by `eql?`.
  it "still reports an Integer that is no key of a Hash with Float keys, and goes on with the file" do
    ["{ 0.0 => \"none\", 1.0 => \"full\" }", "{ -0.0 => \"none\", 1 => \"full\" }"].each do |rates|
      body = "ops.each { |op| l = RATES[op]; l.upcase }; \"x\".no_such_method"
      rows = diagnostics(with_local(body, ops: "[0, 1]", methods: "RATES = #{rates}.freeze")).map(&:rule)
      expect(rows).to include("call.undefined-method").and(satisfy { |rules| rules.size == 2 })
    end
  end

  it "reports nothing on Integer elements that are keys" do
    body = "ERASE; ops.each { |op| l = NAMES[op]; l.upcase }"
    names = "NAMES = { 1 => \"one\", 2 => \"two\" }.freeze"
    expect(possible_nils(with_local(body, ops: "[1, 2]", methods: names))).to eq(0)
  end

  # `ops` is not the only name of the array it stores.
  {
    "a second local" => ["all = ops = [:add, :sub]", "all << :mul"],
    "a second local in parentheses" => ["all = (ops = [:add, :sub])", "all << :mul"],
    "a list" => ["lists = [ops = [:add, :sub]]", "lists.first << :mul"],
    "a Hash" => ["h = { a: (ops = [:add, :sub]) }", "h[:a] << :mul"],
    "a method" => ["keep(ops = [:add, :sub])", "$kept << :mul"],
    "a branch" => ["all = (ops = [:add, :sub] if ARGV)", "all << :mul"],
    "a `begin` block's answer" => ["all = begin\n ops = [:add, :sub]\nend", "all << :mul"],
    "a multiple assignment" => ["ops, n = [:add, :sub], 1", "ops << :mul if n"]
  }.each do |label, (write, change)|
    it "still reports where the array is stored in #{label} too" do
      source = with_local("ERASE; #{change}; LOOKUP", methods: "def keep(list) = $kept = list", ops: "WRITE")
      expect(possible_nils(source.sub("ops = WRITE", write))).to eq(1)
    end
  end

  it "still reports where two instance variables hold the array" do
    source = with_ivar("ERASE; LOOKUP", ops: "@all = [:add, :sub]", methods: "def fill = @all << :mul")
    expect(possible_nils(source)).to eq(1)
    expect(possible_nils(source.sub("@ops = @all", "@all = @ops"))).to eq(1)
  end

  # Each changes `@ops`, or hands it on, from outside the method that reads it.
  {
    "a subclass stores other literals" =>
      "class Q < P\n  def initialize\n    super\n    @ops = [:add, :mul]\n  end\nend\nQ.new.run",
    "a method of a subclass stores other literals" => "class Q < P\n  def reset = @ops = [:mul]\nend\nQ.new.run",
    "a subclass has a writer" => "class Q < P\n  attr_accessor :ops\nend\nq = Q.new\nq.ops = [:mul]\nq.run",
    "a block stores other literals" => "pr = P.new\npr.instance_exec { @ops = [:mul] }\npr.run",
    "`super` in `initialize` is handed it" =>
      "class Q < P\n  def initialize\n    super << :mul\n  end\nend\nQ.new.run",
    "a delegator names it" =>
      "class P\n  extend Forwardable\n  def_delegators :@ops, :<<\nend\npr = P.new\npr << :mul\npr.run",
    "a delegator names its reader" =>
      "class P\n  attr_reader :ops\n  extend Forwardable\n  def_delegator :ops, :<<, :add\nend\nP.new.add(:mul)",
    "`alias` names its reader" => "class P\n  attr_reader :ops\n  alias list ops\nend\nP.new.list << :mul",
    "`alias_method` names its reader" =>
      "class P\n  attr_reader :ops\n  alias_method \"list\", \"ops\"\nend\nP.new.list << :mul",
    "a block argument names its reader" =>
      "class P\n  attr_reader :ops\nend\n[P.new].each { |pr| [pr].map(&:ops)[0] << :mul }",
    "an interpolated symbol may name it" =>
      "class P\n  attr_reader :ops\nend\nP.new.then(&:\"op\#{\"s\"}\") << :mul",
    "a caller changes what `||=` reads" =>
      "class P\n  attr_reader :ops\nend\npr = P.new\n(pr.ops ||= []) << :mul\npr.run",
    "a caller changes what `&&=` reads" =>
      "class P\n  attr_reader :ops\nend\npr = P.new\nx = (pr.ops &&= 1)\nx << :mul\npr.run",
    "a caller changes what `+=` reads" =>
      "class P\n  attr_reader :ops\nend\npr = P.new\nx = (pr.ops += [])\nx << :mul\npr.run",
    "a caller changes what `||=` has from `run`" => "pr = P.new\nx = (pr.run ||= [])\nx << :mul\npr.run",
    "an Enumerator may call its reader" =>
      "class P\n  attr_reader :ops\nend\nnm = \"op\" + \"s\"\npr = P.new\npr.enum_for(nm).each { 1 } << :mul\npr.run",
    "a String may name it" => "pr = P.new\npr.instance_variable_get(\"@o\" + \"ps\") << :mul\npr.run",
    "a caller changes what `run` answers" => "pr = P.new\npr.run << :mul\npr.run",
    "a block hands on what `run` answers" => "pr = P.new\n[pr].map { |q| q.run }.first << :mul\npr.run",
    "a symbol names the method that answers it" => "pr = P.new\npr.then(&:run) << :mul\npr.run",
    "`super` is what `run` answers" => "class Q < P\n  def run\n    super << :mul\n  end\nend\nQ.new.run"
  }.each do |label, code|
    it "still reports where #{label}" do
      expect(possible_nils("#{with_ivar('ERASE; LOOKUP', ops: '[:add, :sub]')}\n#{code}")).to eq(1)
    end
  end

  # A name the syntax does not show.
  {
    "an interpolated string in a class body" => "class P\n  attr_accessor \"\#{\"op\"}s\"\nend",
    "an interpolated string in a block of a class body" =>
      "class P\n  %w[a op].each { |n| attr_accessor \"\#{n}s\" }\nend",
    "an interpolated string a delegator takes" =>
      "class P\n  extend Forwardable\n  %w[op].each { |n| def_delegators \"@\#{n}s\", :<< }\nend",
    "an interpolated string a macro of the project takes" =>
      "class P\n  extend Lists\n  %w[op].each { |n| list \"\#{n}s\" }\nend",
    "an interpolated string in a macro" =>
      "class P\n  def self.list(n) = attr_accessor(\"\#{n}s\")\n  list :op\nend",
    "an interpolated string given to a class" => "%w[op].each { |n| P.attr_accessor(\"\#{n}s\") }",
    "an interpolated string made a symbol" =>
      "%w[op].each { |n| name = \"\#{n}s\"; list = name.to_sym; P.new.then(&list) << :mul }",
    "strings made symbols by `&:to_sym`" =>
      "%w[op].map { |n| \"\#{n}s\" }.map(&:to_sym).each { |list| P.new.then(&list) << :mul }",
    "a string made a block with `&`" => "%w[op].each { |n| P.new.then(&(n + \"s\").to_sym) << :mul }",
    "`define_singleton_method`" =>
      "%w[ru].each { |n| P.new.define_singleton_method(\"\#{n}n\") { super() << :mul } }",
    "a string made with `+`" => "class P\n  %w[op].each { |n| attr_accessor n + \"s\" }\nend"
  }.each do |label, code|
    it "still reports where #{label} may name the array" do
      source = with_ivar("ERASE; LOOKUP", ops: "[:add, :sub]")
      expect(possible_nils("#{source}\n#{code}\npr = P.new\npr.ops = [:mul]\npr.run")).to eq(1)
    end
  end

  it "reports nothing in a file whose interpolated strings name nothing" do
    body = "ERASE; ops.each { |op| l = BOTH[op]; puts \"\#{op}: \#{l.upcase}\" }"
    methods = "attr_reader :ops\nattr_accessor :title\ndef to_s = \"P \#{ops.size}\""
    expect(possible_nils("#{with_ivar(body, methods: methods)}\nputs \"\#{P.new}\"")).to eq(0)
    expect(possible_nils(with_local(body))).to eq(0)
  end

  it "still reports where Ruby itself may call the method that answers the array" do
    ["to_a", "method_missing(*)", "+(_other)", "each", "call"].each do |name|
      source = with_ivar("ERASE; LOOKUP").sub("def run", "def #{name}")
      expect(possible_nils(source)).to eq(1)
    end
  end

  it "still reports where `for` or `.()` may be handed what the method answers" do
    each = "def each\n  @ops.reverse_each { |op| yield op }\nend\ndef call\n  @ops.reverse_each { |op| op }\nend"
    source = with_ivar("ERASE; LOOKUP; nil", ops: "[:add, :sub]", methods: each)
    expect(possible_nils(source)).to eq(1)
    expect(possible_nils(source.sub("def call", "def check"))).to eq(1)
    expect(possible_nils(source.sub("def each", "def walk"))).to eq(1)
    expect(possible_nils(source.sub("def each", "def walk").sub("def call", "def check"))).to eq(0)
  end

  it "reports nothing where the callers of the method drop what it answers, or a subclass stores known literals" do
    source = with_ivar("ERASE; LOOKUP", methods: "attr_reader :ops")
    expect(possible_nils("#{source}\nP.new.run\nputs P.new.ops.size\n")).to eq(0)
    expect(possible_nils("#{source}\nclass Q < P\n  def reset = @ops = [:add]\nend\n")).to eq(1)
    expect(possible_nils("#{source}\nclass Q < P\n  def reset\n    @ops = [:add]\n    nil\n  end\nend\n")).to eq(0)
  end

  # The elements are read off the syntax: a type recorded in a body the engine types once is the first pass's.
  {
    "a `for` body" => "for line in ARGV\n BODY\n previous = line.to_sym\nend",
    "a block of a method that yields twice" => "twice { |line| BODY; previous = line.to_sym }",
    "a stored proc" => "pr = proc { |line| BODY; previous = line.to_sym }; pr.call(\"mul\"); pr.call(\"mul\")"
  }.each do |label, body|
    it "still reports where an element in #{label} comes from a local" do
      body = "previous = :add\n#{body.sub('BODY',
                                          "list = [previous, :sub]; #{expand('ERASE; LOOKUP').gsub('ops', 'list')}")}"
      twice = "def twice\n  yield \"mul\"\n  yield \"add\"\nend"
      expect(possible_nils(with_local(body, methods: twice))).to eq(1)
    end
  end

  # An array made from a constant or by a method another name may have changed, or by a block that leaves early.
  {
    "a copy of a constant" => "KINDS.dup",
    "a selection of a constant's elements" => "KINDS.select { |kind| kind }",
    "a sum of arrays" => "KINDS + []",
    "a `map` whose block may `next`" => "ARGV.map { |s| (next :mul if s == \"*\") ? :add : :sub }",
    "a `map` whose block may `break`" => "ARGV.map { |s| (break [:mul] if s == \"*\") ? :add : :sub }",
    "a `map` with an argument" => "ARGV.map(1) { |s| s == \"+\" ? :add : :sub }",
    "the elements a block selects" => "[:add, :mul].select { |s| s ? :add : :sub }",
    "a `map` whose first branch is no key" => "ARGV.map { |s| s == \"*\" ? :mul : :add }",
    "a `map` with a second statement" => "ARGV.map { |s| :add; s == \"+\" ? :add : :mul }",
    "a branch without an `else`" => "ARGV.map { |s| :add if s == \"+\" }"
  }.each do |label, value|
    it "still reports where the array is #{label}" do
      expect(possible_nils(with_local("ERASE; LOOKUP", ops: value, methods: "KINDS = [:add, :sub]"))).to eq(1)
    end
  end

  it "still reports where the file has a `map` of its own" do
    list = "class List\n  def initialize = @list = [:add, :sub]\n  def map = @list\n  def fill = @list << :mul\nend"
    body = "ERASE; list = List.new; list.fill; LOOKUP"
    expect(possible_nils(with_local(body, methods: list))).to eq(1)
  end

  {
    "alias map transform" => "`alias`", "alias_method :map, :transform" => "a symbol",
    "alias_method \"map\", \"transform\"" => "a string", "attr_reader :map" => "`attr_reader`",
    "def method_missing(*) = transform { 1 }" => "`method_missing`"
  }.each do |definition, label|
    it "still reports where the file gives a class its `map` by #{label}" do
      bag = "class Bag\n  def initialize(xs) = @map = xs\n  def transform = [yield, @map][1]\n  #{definition}\nend"
      expect(possible_nils(with_local("ERASE; LOOKUP", ops: "Bag.new([:mul]).map { :add }", methods: bag))).to eq(1)
    end
  end

  it "still reports a lookup written with `&&=`" do
    ["l = BOTH[op]; l &&= HALF[op]", "l &&= BOTH[op]"].each do |write|
      expect(possible_nils(with_local("ERASE; ops.each { |op| #{write}; l.upcase }"))).to eq(1)
    end
  end

  it "still reports where the array is changed by `<<=` or by a method the project adds to Array" do
    expect(possible_nils(with_local("ops <<= [:add]; ERASE; LOOKUP"))).to eq(1)
    patch = "class Array\n  def fill_up = push(:mul)\nend"
    expect(possible_nils(with_local("ERASE; ops.fill_up; LOOKUP", methods: patch))).to eq(1)
  end

  it "reads a file with a `super` block whose value may be the array" do
    body = "ERASE; super() { ops.each { |op| op } }; LOOKUP"
    expect(possible_nils(with_ivar(body))).to eq(1)
  end
end
