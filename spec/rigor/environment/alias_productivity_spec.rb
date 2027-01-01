# frozen_string_literal: true

require "spec_helper"
require "rbs"

# Issue #4162 — a type alias that expands to itself with no constructor between has no expansion. The loader's
# `expand_type_alias` declines it, and with it every walk that sees through an alias.
RSpec.describe Rigor::Environment::AliasProductivity do
  def loader_for(rbs)
    Rigor::Environment::RbsLoader.new(virtual_rbs: [["(spec: #4162)", rbs]])
  end

  # Stands for the RBS environment, with an alias table the example controls.
  let(:environment) { Struct.new(:type_alias_decls) }

  def parse(source) = RBS::Parser.parse_type(source)

  def translated(rbs, source)
    Rigor::Inference::RbsTypeTranslator.translate(parse(source), alias_expander: loader_for(rbs)).describe
  end

  {
    "an optional of itself" => ["type spin[T] = ::spin[T]?", "::spin[::Integer]"],
    "itself" => ["type a = ::a", "::a"],
    "a union with itself" => ["type a = ::a | ::Integer", "::a"],
    "an intersection with itself" => ["type a = ::a & ::Integer", "::a"],
    "the first of a mutual pair" => ["type a = ::b\ntype b = ::a?", "::a"],
    "the second of a mutual pair" => ["type a = ::b\ntype b = ::a?", "::b"],
    "a generic alias whose argument grows" => ["type g[T] = ::g[::Array[T]]?", "::g[::Integer]"],
    "an alias three deep that reaches the cycle from outside it" =>
      ["type a = ::a?\ntype o1 = ::a\ntype o2 = ::Integer | ::o1\ntype o3 = ::o2", "::o3"],
    "an alias that reaches itself through the argument of a transparent one" =>
      ["type id[T] = T\ntype via = ::id[::via]", "::via"],
    "an alias that reaches itself through two transparent ones" =>
      ["type id[T] = T\ntype app[T] = ::id[T]\ntype via = ::app[::via]", "::via"]
  }.each do |shape, (rbs, source)|
    it "declines #{shape}, which translates to Dynamic[top]" do
      expect(loader_for(rbs).expand_type_alias(parse(source))).to be_nil
      expect(translated(rbs, source)).to eq("Dynamic[top]")
    end
  end

  # Guards: recursion behind a constructor, and repeated use of one alias, are no cycle. Each keeps its type. The
  # three that use one alias twice hold whatever line of the walk goes: they refuse a design that only asks whether a
  # name was seen before.
  {
    "a JSON type" =>
      ["type json = nil | ::String | ::Array[::json]", "::json",
       "#{'Array[' * 8}Dynamic[top]#{'] | String | nil' * 8}"],
    "recursion through a tuple" => ["type t = [::Integer, ::t]", "::t", "#{'[Integer, ' * 8}Dynamic[top]#{']' * 8}"],
    "recursion through a record" => ["type r = { n: ::r }", "::r", "#{'{ n: ' * 8}Dynamic[top]#{' }' * 8}"],
    "recursion through a proc" => ["type p = ^(::p) -> ::p", "::p", "Proc"],
    "a generic alias used twice side by side" =>
      ["type pair[T] = [T, T]", "[::pair[::Integer], ::pair[::String]]", "[[Integer, Integer], [String, String]]"],
    "a generic alias in its own argument" =>
      ["type box[T] = ::Array[T]", "::box[::box[::Integer]]", "Array[Array[Integer]]"],
    "a transparent alias in its own argument" => ["type id[T] = T", "::id[::id[::Integer]]", "Integer"],
    "an alias that reaches itself only through an argument a constructor holds" =>
      ["type box[T] = ::Array[T]\ntype w = ::box[::w]", "::w", "#{'Array[' * 4}Dynamic[top]#{']' * 4}"],
    "an alias that reaches itself only through an argument the body drops" =>
      ["type drop[T] = ::Integer\ntype d = ::drop[::d]", "::d", "Integer"],
    "an alias that reaches itself only through the argument its body holds in a constructor" =>
      ["type two[S, T] = T | ::Array[S]\ntype t = ::two[::t, ::Integer]", "::t",
       "#{'Array[' * 4}Dynamic[top]#{'] | Integer' * 4}"],
    "an application with an argument missing" =>
      ["type id[T] = T\ntype short = ::id | ::Integer", "::short", "Dynamic[top] | Integer"],
    "an application with an argument too many" =>
      ["type id[T] = T\ntype long = ::id[::long, ::Integer] | ::Integer", "::long", "Dynamic[top] | Integer"],
    "a cycle whose application has the wrong number of arguments" =>
      ["type a[T] = ::a | ::Integer", "::a[::String]", "Dynamic[top] | Integer"],
    "a union with an undeclared alias" => ["type u = ::nosuch | ::Integer", "::u", "Dynamic[top] | Integer"],
    "an endless alias inside a constructor" =>
      ["type a = ::a?\ntype list = ::Array[::a]", "::list", "Array[Dynamic[top]]"]
  }.each do |shape, (rbs, source, expected)|
    it "keeps the type of #{shape}" do
      expect(translated(rbs, source)).to eq(expected)
    end
  end

  it "answers alike whichever alias of a cycle is asked first" do
    rbs = "type a = ::b\ntype b = ::c | ::Integer\ntype c = ::a?\ntype outer = ::b\n"
    names = %w[::a ::b ::c ::outer]

    names.permutation.each do |order|
      loader = loader_for(rbs)
      expect(order.to_h { |name| [name, loader.expand_type_alias(parse(name))] }.values).to all(be_nil)
    end
  end

  it "answers a walk that was cut short afresh" do
    declarations = loader_for("type outer = ::inner | ::Integer\ntype inner = ::String\n").each_type_alias_decl.to_h
    overflows = 1
    cutting = Object.new
    cutting.define_singleton_method(:[]) do |name|
      raise SystemStackError if name.to_s == "::inner" && (overflows -= 1) >= 0

      declarations[name]
    end
    productivity = described_class.new(environment.new(cutting))

    expect { productivity.productive?(parse("::outer").name) }.to raise_error(SystemStackError)
    expect(productivity.productive?(parse("::outer").name)).to be(true)
  end

  it "takes a name nothing declares for productive" do
    expect(described_class.new(environment.new({})).productive?(parse("::nosuch").name)).to be(true)
  end

  # Each alias names the next twice, so without kept answers the last is looked up 2**12 times and more. With them it
  # is looked up once for its walk and once at each of the two applications, for the number of its parameters.
  it "walks each alias once" do
    chain = (0...12).map { |i| "type n#{i} = ::n#{i + 1} | ::n#{i + 1}?" }
    declarations = loader_for("#{chain.join("\n")}\ntype n12 = ::Integer\n").each_type_alias_decl.to_h
    lookups = Hash.new(0)
    counting = Object.new
    counting.define_singleton_method(:[]) { |name| (lookups[name.to_s] += 1) && declarations[name] }

    expect(described_class.new(environment.new(counting)).productive?(parse("::n0").name)).to be(true)
    expect(lookups.fetch("::n12")).to eq(3)
  end
end
