# frozen_string_literal: true

require "spec_helper"

# Issue #4544 — `Kernel#Array(v)` is `[]` for nil, then what `to_ary` answers, then what `to_a` answers, then `[v]`.
# Every row was run on Ruby 4.0.10. `Array[Dynamic[top]]` is the answer where a conversion exists, or may exist, whose
# elements Rigor does not know.
RSpec.describe "Kernel#Array over a value that converts (#4544)", type: :runner do
  def findings(source, **)
    analyze(source, **).diagnostics.reject { |d| d.severity == :info }.map(&:message)
  end

  def dumped(source, sig: {})
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig)
      .diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
  end

  # The type of `Array(v)` for a parameter `v` a signature types.
  def dumped_param(type, source: "", sig: "")
    dumped("#{source}\nclass Holder\n  def run(v)\n    dump_type(Array(v))\n  end\nend\n",
           sig: { "holder.rbs" => "class Holder\n  def run: [T] (#{type} v) -> void\nend\n#{sig}" })
  end

  let(:unknown) { ["Array[Dynamic[top]]"] }

  it "reports nothing for the issue's programs, and still reports a misspelling on an element" do
    expect(findings("a = Array(1..3)\nputs a.first + 1\n")).to eq([])
    mutated = "TABLE = { a: 1 }\ndef grow = TABLE[:b] = 2\nArray(TABLE).first.last\n" \
              "LIST = [1]\ndef more = LIST << 2\nArray(LIST).first.succ\n"
    expect(findings(mutated)).to eq([])
    expect(findings("Array(1..3).first.upcasex\n")).to eq(["undefined method `upcasex' for 1"])
    expect(findings("Array(1).first.upcase\n")).to eq(["undefined method `upcase' for 1"])
  end

  {
    "Range[Integer]" => "Array[Integer]",
    "Set[Symbol]" => "Array[Symbol]",
    "Enumerator[Integer, void]" => "Array[Integer]",
    "Enumerator::Lazy[Integer, void]" => "Array[Integer]",
    "MatchData" => "Array[String?]",
    "Integer | Range[String] | nil" => "Array[Integer | String]"
  }.each do |type, answer|
    it "answers the elements of a #{type} typed by a signature" do
      expect(dumped_param(type)).to eq([answer])
    end
  end

  it "answers a literal Range, ENV and a Time as their to_a does" do
    %w[(1..3) ("a".."c") ENV Time.now].each do |value|
      converted, explicit = dumped("dump_type(Array(#{value}))\ndump_type(#{value}.to_a)\n")
      expect(converted).to eq(explicit)
    end
  end

  {
    "a Struct" => "V = Struct.new(:a)",
    "a to_a" => "class V; def initialize(*) = nil; def to_a = [1]; end",
    "a to_ary" => "class V; def initialize(*) = nil; def to_ary = [1]; end",
    "a private to_a" => "class V; def initialize(*) = nil; private def to_a = [1]; end",
    "an inherited to_a" => "class B; def initialize(*) = nil; def to_a = [1]; end\nclass V < B; end",
    "a mixed-in to_a" => "module M; def to_a = [1]; end\nclass V; include M; def initialize(*) = nil; end",
    "an aliased to_a" => "class V; def initialize(*) = nil; def xs = [1]; alias to_a xs; end",
    "an attr_reader named to_a" => "class V; attr_reader :to_a; def initialize(*) = nil; end",
    "a define_method of to_a" => "class V; define_method(:to_a) { [1] }; def initialize(*) = nil; end",
    "a to_a on an RBS ancestor of its superclass" =>
      "class Exception; def to_a = [1]; end\nclass V < ArgumentError; end",
    "method_missing" => "class V; def initialize(*) = nil; def method_missing(n, *) = n == :to_a ? [7] : super; end",
    "respond_to_missing? alone" =>
      "class V; def initialize(*) = nil; def respond_to_missing?(n, _p = false) = n == :to_a; end",
    "Enumerable" => "class V; include Enumerable; def initialize(*) = nil; def each = yield(1); end",
    "an unnamed mixin" => "MODS = [Enumerable]\nclass V; include(*MODS); def initialize(*) = nil; end",
    "a superclass with no RBS" => "class V < ActiveSupport::HashWithIndifferentAccess; end",
    "a mixin with no RBS" => "class V; include Unknown::Mod; def initialize(*) = nil; end",
    "a Class.new(Hash) superclass" => "V = Class.new(Hash)",
    "a Data with its own to_a" => "V = Data.define(:a) { def to_a = [1] }"
  }.each do |label, source|
    it "claims no element for a class with #{label}" do
      expect(dumped("#{source}\ndump_type(Array(V.new(1)))\n")).to eq(unknown)
    end
  end

  it "claims no element where the value may be anything" do
    %w[Object Kernel Comparable].each { |type| expect(dumped_param(type)).to eq(unknown) }
    expect(dumped_param("M", source: "module M; def hi = 1; end", sig: "module M\nend\n")).to eq(unknown)
  end

  it "claims no element for a signature's to_ary, or a to_a that answers no Array" do
    sig = "class Ary\n  def to_ary: () -> Array[Symbol]\nend\nclass Odd\n  def to_a: () -> nil\nend\n"
    expect(dumped_param("Ary", sig: sig)).to eq(unknown)
    expect(dumped_param("Odd", sig: sig)).to eq(unknown)
  end

  it "claims no element for a core class whose to_a, or Object's, the project writes" do
    expect(dumped("class Range\n  def to_a = [:x]\nend\ndump_type(Array(1..3))\n")).to eq(unknown)
    expect(dumped("class Object\n  def to_a = [:x]\nend\ndump_type(Array(1))\n")).to eq(unknown)
    mixed = "module M; def to_a = [:x]; end\nclass Object; include M; end\n"
    expect(dumped("#{mixed}dump_type(Array(1))\n")).to eq(unknown)
  end

  # The patch file sits outside `paths:`, so only the pre_eval registry knows its `def`.
  it "claims no element when a pre_eval: file writes Range#to_a" do
    files = { "lib/code.rb" => %(require "rigor/testing"\ninclude Rigor::Testing\ndump_type(Array(1..3))\n),
              "patches/range.rb" => "class Range\n  def to_a = [:x]\nend\n" }
    result = analyze(files: files, config: { "paths" => ["lib"], "pre_eval" => ["patches/range.rb"] })
    expect(result.diagnostics.map(&:message).grep(/\Adump_type: /)).to eq(["dump_type: Array[Dynamic[top]]"])
  end

  # A Set or Hash literal may have grown by the time it is converted, so no program here may be reported. `V` is the
  # value, `N` / `O` an added and an original element.
  {
    "a length test" => 'puts "x" if Array(V).size > 1',
    "a destructuring" => "_first, second = Array(V)\n  second.length",
    "a comparison of the first element" => 'puts "x" if Array(V).first == N',
    "include?" => 'puts "x" if Array(V).include?(N)',
    "a comparison in each" => 'Array(V).each { |x| puts "x" if x == N }',
    "find" => 'puts "x" if Array(V).find { |x| x == N }',
    "a class test" => 'Array(V).each { |x| puts "x" if x.is_a?(String) }',
    "a case over the elements" =>
      "Array(V).each do |x|\n    case x\n    when O then puts 1\n    when N then puts 2\n    end\n  end"
  }.each do |label, read|
    {
      "Set" => ["Set[:a]", "add(:b)", "merge([:b])", ":b", ":a"],
      "empty Set" => ["Set.new", "add(:b)", "merge([:b])", ":b", ":a"],
      "Hash" => ["{ a: 1 }", "store(:b, 1)", "merge!(b: 1)", "[:b, 1]", "[:a, 1]"]
    }.each do |type, (literal, add, merge, new, old)|
      it "reports nothing for #{label} of a #{type} that grows elsewhere" do
        body = ->(value) { read.gsub(/\bV\b/, value).gsub(/\bN\b/, new).gsub(/\bO\b/, old) }
        programs = [add, merge].flat_map do |grow|
          ["SEEN = #{literal}\ndef mark = SEEN.#{grow}\ndef report\n  #{body['SEEN']}\nend\n",
           "$seen = #{literal}\ndef mark = $seen.#{grow}\ndef report\n  #{body['$seen']}\nend\n",
           "class Box\n  attr_reader :names\n  def initialize = @names = #{literal}\n  " \
           "def report\n  #{body['@names']}\n  end\nend\nb = Box.new\nb.names.#{grow}\nb.report\n",
           "def report\n  mine = #{literal}\n  other = mine\n  other.#{grow}\n  #{body['mine']}\nend\n"]
        end
        expect(programs.to_h { |program| [program, findings(program)] }.reject { |_, found| found.empty? }).to eq({})
      end
    end
  end

  it "reports nothing for a method of a class added later" do
    grown = "SEEN = Set[:a]\ndef mark = SEEN.add(\"b\")\ndef report = Array(SEEN).last.unpack(\"C\")\n"
    expect(findings(grown)).to eq([])
    grown = "$seen = { a: 1 }\ndef mark = $seen.store(:b, \"s\")\n" \
            "def report = Array($seen).each { |_, v| v.unpack(\"C\") }\n"
    expect(findings(grown)).to eq([])
  end

  it "keeps the Tuple of a Range literal and a Time, and the pair of a Hash" do
    source = "dump_type(Array(1..3))\ndump_type(Array(Time.now).size)\ndump_type(Array({ a: 1 }))\n" \
             "dump_type(Array(Set[:a]))\ndump_type(Array(Set[[1]]))\n"
    expect(dumped(source)).to eq(["[1, 2, 3]", "10", "Array[[Dynamic[top] | Symbol, Dynamic[top] | Integer]]",
                                  "Array[Dynamic[top] | Symbol]", "Array[Array[Integer] | Dynamic[top]]"])
  end

  it "keeps the elements a signature states, literal ones excepted" do
    expect(dumped_param("Set[[Integer, String]]")).to eq(["Array[[Integer, String]]"])
    expect(dumped_param("Hash[:a, Integer]")).to eq(["Array[[Dynamic[top] | Symbol, Integer]]"])
  end

  it "keeps each pair of a Hash whose values differ" do
    pairs = "[Dynamic[top] | String, Dynamic[top] | Symbol] | [Dynamic[top] | Symbol, Dynamic[top] | Integer]"
    expect(dumped("dump_type(Array({ a: 1, \"b\" => :c }))\n")).to eq(["Array[#{pairs}]"])
  end

  it "keeps no lone nil of a Set of nil" do
    source = "SEEN = Set[nil]\ndef mark = SEEN.add(\"b\")\ndef report = Array(SEEN).last.upcase\n"
    expect(findings(source)).to eq([])
    expect(dumped("dump_type(Array(Set[nil]))\n")).to eq(["Array[Dynamic[top]?]"])
  end

  it "counts a method_missing a signature declares" do
    sig = "class V\n  def method_missing: (*untyped) -> untyped\nend\n"
    expect(dumped_param("V", source: "class V; end", sig: sig)).to eq(unknown)
  end

  it "claims no element where a module included in Object declares a to_a reader" do
    source = "module M; attr_reader :to_a; end\nclass Object; include M; end\n"
    expect(dumped("#{source}dump_type(Array(1))\n")).to eq(unknown)
  end

  it "keeps a bool a signature states, at every position" do
    expect(dumped_param("Hash[Symbol, bool]")).to eq(["Array[[Symbol, bool]]"])
    expect(dumped_param("Set[bool]")).to eq(["Array[bool]"])
    expect(dumped_param("Set[bool | Symbol | nil]")).to eq(["Array[bool | Symbol | nil]"])
    body = "class Holder\n  def run(v)\n    Array(v).each { |_, on| on.upcase }\n  end\nend\n"
    sig = { "holder.rbs" => "class Holder\n  def run: (Hash[Symbol, bool] v) -> void\nend\n" }
    expect(findings(body, sig: sig)).to include(a_string_matching(/undefined method .upcase' for /))
  end

  # A limit: the carrier does not say whether a signature or a literal put the values there.
  it "widens a literal union a signature states" do
    expect(dumped_param("Set[:asc | :desc]")).to eq(["Array[Dynamic[top] | Symbol]"])
    expect(dumped_param("Hash[Symbol, true]")).to eq(["Array[[Symbol, Dynamic[top] | TrueClass]]"])
  end

  it "claims no empty Array for an Enumerator over an empty literal" do
    expect(dumped("dump_type(Array([].each))\n")).to eq(unknown)
    expect(dumped_param("Set[bot]")).to eq(unknown)
  end

  it "claims no element for a class whose signature does not resolve" do
    expect(dumped_param("untyped", source: "class V; end\ndump_type(Array(V.new))", sig: "class V < Nope\nend\n").first)
      .to eq(unknown.first)
  end

  it "answers an empty Array for a value typed NilClass, as for nil" do
    expect(dumped_param("NilClass")).to eq(["Array[bot]"])
    expect(dumped("dump_type(Array(nil))\n")).to eq(["Array[bot]"])
  end

  it "keeps a class object whole, whatever its instances convert to" do
    source = "class V; def to_a = [1]; end\nS = Struct.new(:a)\nclass D < Data.define(:a); def to_a = [1]; end\n" \
             "%w[x].each { dump_type(Array(Set)) }\ndump_type(Array(Range))\ndump_type(Array(Hash))\n" \
             "dump_type(Array(V))\ndump_type(Array(rand > 0.5 ? 1 : S))\ndump_type(Array(rand > 0.5 ? 1 : D))\n"
    expect(dumped(source)).to eq(["[singleton(Set)]", "[singleton(Range)]", "[singleton(Hash)]", "[singleton(V)]",
                                  "Array[1 | singleton(S)]", "Array[1 | singleton(D)]"])
  end

  it "claims no element for self in a module no signature declares" do
    expect(dumped("module M; def me = dump_type(Array(self)); end\n")).to eq(unknown)
  end

  ["def to_ary = [1]", "def method_missing(*) = [1]"].each do |hook|
    it "claims no element where `#{hook}` reaches the class through a variable" do
      source = "module M; #{hook}; end\nclass V; def v = 1; end\nk = V\nk.include(M)\n"
      expect(dumped("#{source}dump_type(Array(V.new))\n")).to eq(unknown)
    end
  end

  %w[to_a to_ary].each do |hook|
    %w[Object Kernel].each do |owner|
      it "counts a #{hook} a signature declares on #{owner}" do
        keyword = owner == "Object" ? "class" : "module"
        sig = "#{keyword} #{owner}\n  def #{hook}: () -> Array[Symbol]\nend\n"
        answer = hook == "to_a" ? ["Array[Symbol]"] : unknown
        expect(dumped_param("Integer", sig: sig)).to eq(answer)
        expect(dumped_param("Set[Integer]", sig: sig)).to eq(hook == "to_a" ? ["Array[Integer]"] : unknown)
        ["class V < StandardError; end", "class V; def hi = 1; end", "class B; end\nclass V < B; end",
         "class V; include Comparable; end"].each do |declared|
          source = "#{declared}\ndump_type(Array(V.new))\n"
          expect(dumped(source, sig: { "object.rbs" => sig })).to eq(unknown)
        end
      end
    end
  end

  # `[v]`, as before.
  {
    "no conversion" => "class V; def initialize(*) = nil; end",
    "an empty body" => "class V; end",
    "a superclass RBS knows" => "class V < StandardError; end",
    "mixins that do not convert" =>
      "module M; end\nmodule N; def n = 1; end\n" \
      "class V; include Comparable; include M; include N; def initialize(*) = nil; end"
  }.each do |label, source|
    it "keeps the one element for a class with #{label}" do
      expect(dumped("#{source}\ndump_type(Array(V.new))\n")).to eq(["Array[V]"])
    end
  end

  it "keeps the one element for a scalar, a Proc, a class and a Data" do
    source = "P = Data.define(:a)\nclass Q < Data.define(:a); def q = 1; end\n" \
             "dump_type(Array(1))\ndump_type(Array(\"a\"))\ndump_type(Array(:a))\ndump_type(Array(-> {}))\n" \
             "dump_type(Array(String))\ndump_type(Array(P.new(a: 1)))\ndump_type(Array(Q.new(a: 1)))\n"
    expect(dumped(source)).to eq(["Array[1]", "Array[\"a\"]", "Array[:a]", "Array[Proc]", "[singleton(String)]",
                                  "[P(a: 1)]", "[Q(a: 1)]"])
  end

  it "joins what each member of a union contributes" do
    source = "class V; def to_a = [1]; end\nclass W; end\nP = Data.define(:a)\n" \
             "dump_type(Array(rand > 0.5 ? V.new : W.new))\ndump_type(Array(rand > 0.5 ? 1 : P.new(a: 1)))\n"
    expect(dumped(source)).to eq(["Array[Dynamic[top] | W]", "Array[1 | P(a: 1)]"])
  end

  it "keeps the elements of a constant a method mutates gradual, and never answers an empty Array" do
    source = "H = { a: 1 }\ndef h = H[:b] = 2\nL = [1]\ndef l = L << 2\nS = +\"x\"\ndef s = S << \"y\"\n" \
             "E = {}\ndef e = E[:b] = 2\n" \
             "dump_type(Array(H))\ndump_type(Array(L))\ndump_type(Array(S))\ndump_type(Array(E))\n"
    pairs = "Array[Dynamic[[Dynamic[top], Dynamic[top]]]]"
    expect(dumped(source)).to eq([pairs, "Array[Dynamic[top]]", "Array[Dynamic[String]]", pairs])
  end

  # Guard: these never reach a conversion.
  it "leaves an untyped value, an interface and a type variable to the RBS overloads" do
    answers = ["untyped", "_Each[Integer]", "T"].map { |type| dumped_param(type) }
    expect(answers).to all(eq(["Dynamic[Array[Dynamic[top]] | [Dynamic[top]]]"]))
  end
end
