# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/overload_reach"
require_relative "../../../support/overload_reach_walk"

# ADR-140 WD2 to WD4 (#3790, slice S2): the walk, its ties, its priors and the two answers, on declarations each example
# spells. `rbs_dispatch/block_probe_reach_spec.rb` reads the block answer through the engine.
RSpec.describe Rigor::Inference::MethodDispatcher::OverloadReach do
  let(:c) { Rigor::Type::Combinator }

  let(:dog_or_cat) do
    "(ReachTruth::Dog) { (Integer) -> void } -> :dog | (ReachTruth::Cat) { (String) -> void } -> :cat"
  end

  # The same shape over two core classes, which alone the class row proves apart (ADR-140, amendment 2026-12-31).
  let(:int_or_str) { "(Integer) { (Integer) -> void } -> :dog | (String) { (String) -> void } -> :cat" }

  def nominal(name, args = []) = Rigor::Type::Combinator.nominal_of(name, type_args: args)
  def animal(name) = nominal("ReachTruth::#{name}")
  def const(value) = Rigor::Type::Combinator.constant_of(value)
  def shape(pairs, **) = Rigor::Type::HashShape.new(pairs, **)

  def walked(declarations, args, annotations: [], **)
    definition = OverloadReachWalk.definition(*Array(declarations), annotations: annotations)
    OverloadReachWalk.walk.reach(definition, args, OverloadReachWalk.call(**))
  end

  def arms(...) = OverloadReachWalk.arms(walked(...))
  def returned(...) = OverloadReachWalk.returned(walked(...))
  def block_params(...) = OverloadReachWalk.block_params(walked(...))

  describe "the walk" do
    it "reaches the one arm of the argument's class, wherever it is declared" do
      expect(arms(int_or_str, [nominal("String")], block: true)).to eq([[":cat", :all]])
      expect(returned(int_or_str, [nominal("String")], block: true)).to eq(":cat")
      expect(block_params(int_or_str, [nominal("String")], block: true)).to eq(["String"])
    end

    it "keeps an arm of another project class in reach, which a signature cannot rule out" do
      expect(arms(dog_or_cat, [animal("Cat")], block: true)).to eq([[":dog", :unknown], [":cat", :all]])
      expect(block_params(dog_or_cat, [animal("Cat")], block: true)).to be_nil
    end

    it "stops at the first arm that takes everything" do
      overloads = "(ReachTruth::Animal) -> :base | (Object) -> :obj"
      expect(arms(overloads, [animal("Dog")])).to eq([[":base", :all]])
      expect(arms(overloads, [nominal("Object")])).to eq([[":base", :part], [":obj", :all]])
    end

    it "reaches both arms a supertype overlaps, and joins them plainly" do
      expect(arms(dog_or_cat, [animal("Animal")], block: true)).to eq([[":dog", :part], [":cat", :part]])
      expect(returned(dog_or_cat, [animal("Animal")], block: true)).to eq(":cat | :dog")
    end

    it "reaches every arm for an untyped argument, and joins them as Dynamic" do
      expect(arms(dog_or_cat, [c.untyped], block: true)).to eq([[":dog", :unknown], [":cat", :unknown]])
      expect(returned(dog_or_cat, [c.untyped], block: true)).to eq("Dynamic[:cat | :dog]")
    end

    # `_Each[X]` over a free variable of the overload takes what `_Each` takes, so it ends the walk as `_Each` would.
    it "ends at an interface over the overload's own free variables" do
      array = nominal("Array", [nominal("Integer")])
      [["[X] (_Each[X])", 1], ["[X, Y] (_Each[X], _Each[Y])", 2],
       ["[X] (array[X])", 1], ["[X, Y] (RBS::Ops::_CaseEqual[X, Y])", 1]].each do |params, count|
        expect(arms("#{params} -> :free | (*untyped) -> :rest", [array] * count)).to eq([[":free", :all]]), params
      end
    end

    it "goes on past an interface whose type arguments something constrains" do
      array = nominal("Array", [nominal("Integer")])
      ["(_Each[Integer])", "(_Each[untyped])", "(_Each[Elem])", "[X < Integer] (_Each[X])", "[X > Integer] (_Each[X])",
       "[X] (_Each[Array[X]])", "[X] (RBS::Ops::_CaseEqual[X, X])", "[X] (_Each[X], ?X)", "[X] (_Each[X], ?Array[X])",
       "[X] (_Each[X], ?singleton(X))", "[X, Y < Array[X]] (_Each[X], ?Y)", "[U] (*_Each[U])",
       "[X] (_Each[X], ?singleton(Array)[X])"].each do |params|
        reached = arms("#{params} -> :held | (*untyped) -> :rest", [array])
        expect(reached).to eq([[":held", :unknown], [":rest", :all]]), params
      end
    end

    it "folds an arm's pairs to the weakest" do
      overloads = "(Integer, Integer) -> :a | (Integer, untyped) -> :b | (Integer, String) -> :c"
      expect(arms(overloads, [nominal("Numeric"), nominal("String")])).to eq([[":b", :part], [":c", :part]])
      expect(arms(overloads, [nominal("Numeric"), c.untyped])).to eq(
        [[":a", :unknown], [":b", :part], [":c", :unknown]]
      )
    end

    it "takes everything with an arm of no pairs" do
      expect(arms("() -> :none | (?Integer) -> :int", [])).to eq([[":none", :all]])
    end

    it "keeps an untyped (?) parameter list undecided" do
      expect(arms("(?) -> :any | () -> :none", [])).to eq([[":any", :unknown], [":none", :all]])
      expect(arms("(?) -> :any | (Integer) -> :int", [const(1)])).to eq([[":any", :unknown], [":int", :all]])
    end

    it "reads self, instance and a class type variable through the receiver substitution, each its own" do
      site = { self_type: nominal("Integer"), instance_type: nominal("String"), vars: { Elem: nominal("Symbol") } }
      overloads = "(self) -> :self | (instance) -> :instance | (Elem) -> :elem | (Object) -> :object"
      expect(arms(overloads, [nominal("Integer")], **site)).to eq([[":self", :all]])
      expect(arms(overloads, [nominal("String")], **site)).to eq([[":instance", :all]])
      expect(arms(overloads, [nominal("Symbol")], **site)).to eq([[":elem", :all]])
      expect(arms(overloads, [nominal("Float")], **site)).to eq([[":object", :all]])
    end

    it "reads a rigor:v1:param: override in place of the declared parameter" do
      overloads = "(untyped id) -> :id | (untyped other) -> :other"
      note = ["rigor:v1:param: id non-empty-string"]
      expect(arms(overloads, [const("a")], annotations: note)).to eq([[":id", :all]])
      expect(arms(overloads, [nominal("Integer")], annotations: note)).to eq([[":id", :unknown], [":other", :all]])
      expect(arms(overloads, [c.untyped], annotations: note)).to eq([[":id", :unknown], [":other", :all]])
    end

    it "joins nothing where the reached arms return one type, or where one arm is reached" do
      expect(returned("(Integer) -> :x | (String) -> :x", [c.untyped])).to eq(":x")
      reached = walked("(ReachTruth::Walker) -> :w | () -> :none", [c.union(animal("Dog"), animal("Cat"))])
      expect(OverloadReachWalk.arms(reached)).to eq([[":w", :unknown]])
      expect(reached.return_answer { |_, args| args.first }.type).to eq(c.union(animal("Dog"), animal("Cat")))
    end

    it "answers a frozen value" do
      reached = walked(dog_or_cat, [animal("Cat")], block: true)
      expect([reached, reached.arms, reached.arms.first, reached.arms.first.argument_lists]).to all(be_frozen)
    end
  end

  describe "no position" do
    # Parameters with pairwise disjoint domains, and arguments that take one, several or none of them.
    let(:disjoint) { { "Integer" => ":i", "String" => ":s", "Symbol" => ":d", "nil" => ":n" } }
    let(:arguments) do
      [nominal("Integer"), nominal("String"), nominal("Symbol"), nominal("Float"), nominal("Object"),
       const(nil), c.untyped, c.union(nominal("Integer"), const(nil)), c.union(nominal("String"), nominal("Float")),
       c.dynamic(c.union(nominal("Integer"), nominal("String"))), c.union(c.untyped, nominal("Integer"))]
    end

    it "answers alike for every order of arms with pairwise disjoint domains" do
      arguments.each do |arg|
        answers = disjoint.to_a.permutation.map do |order|
          declaration = order.map { |param, result| "(#{param}) { (#{param}) -> void } -> #{result}" }.join(" | ")
          reached = walked(declaration, [arg], block: true)
          [OverloadReachWalk.returned(reached), OverloadReachWalk.block_params(reached)]
        end
        expect(answers.uniq.size).to eq(1), "#{arg.describe}: #{answers.uniq.inspect}"
      end
    end
  end

  describe "the block answer" do
    it "binds nothing where the reached arms disagree" do
      expect(block_params(dog_or_cat, [c.untyped], block: true)).to be_nil
      expect(block_params(dog_or_cat, [animal("Animal")], block: true)).to be_nil
    end

    it "binds what every reached arm declares alike" do
      overloads = "(Integer) { (Symbol) -> void } -> :i | (String) { (Symbol) -> void } -> :s"
      expect(block_params(overloads, [c.untyped], block: true)).to eq(["Symbol"])
    end

    def supplied(overloads, args)
      supplied = []
      answer = walked(overloads, args, block: true).block_answer do |method_type, given|
        supplied << given.map(&:describe)
        method_type.block.type.required_positionals.zip(given).map(&:last)
      end
      [supplied, answer&.map(&:describe)]
    end

    it "joins one arm's argument lists before its block parameters are read" do
      arg = c.union(nominal("Integer"), nominal("Symbol"))
      expect(supplied("[T] (T) { (T) -> void } -> :a", [arg])).to eq([[["Integer | Symbol"]], ["Integer | Symbol"]])
      # Past the cap the argument is one list, read whole, and the answer is the same.
      wide = c.union(*%i[a b c d e f g h i].map { |name| const(name) })
      expect(supplied("[T] (T) { (T) -> void } -> :a", [wide]).last).to eq([wide.describe])
    end

    it "joins only the lists that reach the arm" do
      overloads = "[T < Integer] (T) { (T) -> void } -> :a | [T] (T) { (T) -> void } -> :b"
      arg = c.union(nominal("Integer"), nominal("Symbol"))
      expect(supplied(overloads, [arg]).first).to eq([["Integer"], ["Symbol"]])
    end

    it "joins the arguments as given, a facet's member as its Dynamic" do
      arg = c.dynamic(c.union(nominal("Integer"), nominal("Symbol")))
      expect(supplied("[T] (T) { (T) -> void } -> :a", [arg]).first).to eq([["Dynamic[Integer | Symbol]"]])
    end

    it "binds nothing for one arm whose joined lists one member does not reach" do
      overloads = "(Integer) { (Integer) -> void } -> :a"
      expect(supplied(overloads, [c.union(nominal("Integer"), nominal("Symbol"))])).to eq([[], nil])
    end

    it "tells a varying block supply from a fixed one of the same types" do
      supply = lambda do |overloads|
        walked(overloads, [c.untyped], block: true).block_answer do |method_type, _|
          fun = method_type.block.type
          params = fun.required_positionals + fun.optional_positionals
          Rigor::Inference::VaryingBlockSupply.of(fun, params.map { |param| OverloadReachWalk.translate(param.type) })
        end
      end
      expect(supply.call("(Integer) { (Symbol) -> void } -> :i | (String) { (?Symbol) -> void } -> :s")).to be_nil
      expect(supply.call("(Integer) { (?Symbol) -> void } -> :i | (String) { (?Symbol) -> void } -> :s"))
        .to eq([nominal("Symbol")])
    end
  end

  describe "no arm" do
    it "answers an explicit no-arm value, never the first overload" do
      reached = walked(int_or_str, [nominal("Symbol")], block: true)
      expect(reached).to be_none
      expect(reached.arms).to eq([])
      expect(reached.return_answer { raise "no overload to translate" }).to be_nil
      expect(reached.block_answer { raise "no overload to translate" }).to be_nil
    end

    it "declines where the caller cannot translate a reached return" do
      reached = walked(dog_or_cat, [c.untyped], block: true)
      expect(reached.return_answer { |mt, _| mt.type.return_type.to_s == ":cat" ? nil : const(:dog) }).to be_nil
    end

    it "keeps a union argument with a member no arm takes gradual, and binds no block parameter" do
      # `1 + 1r` goes through `coerce`, which no overload here declares.
      overloads = "(Integer) { (Integer) -> void } -> Integer | (Float) { (Float) -> void } -> Float"
      arg = c.union(nominal("Integer"), nominal("Rational"))
      expect(returned(overloads, [arg], block: true)).to eq("Dynamic[Integer]")
      expect(block_params(overloads, [arg], block: true)).to be_nil
      expect(block_params(overloads, [nominal("Integer")], block: true)).to eq(["Integer"])
    end
  end

  describe "a method with one overload" do
    it "keeps its declared return whatever the arguments" do
      overload = "(Integer) { (Integer) -> void } -> :only"
      expect(returned(overload, [nominal("String")])).to eq(":only")
      expect(returned(overload, [], block: true)).to eq(":only")
      expect(returned(overload, [c.union(nominal("Integer"), nominal("String"))], block: true)).to eq(":only")
    end

    it "binds its block parameters only where the arguments reach it" do
      overload = "(Integer) { (Integer) -> void } -> :only"
      expect(block_params(overload, [c.untyped], block: true)).to eq(["Integer"])
      expect(block_params(overload, [nominal("String")], block: true)).to be_nil
    end
  end

  describe "the call's shape" do
    it "filters by arity" do
      overloads = "() -> :none | (Integer, ?Integer) -> :two | (Integer, *Integer, String) -> :rest"
      one = const(1)
      expect(arms(overloads, [])).to eq([[":none", :all]])
      expect(arms(overloads, [one])).to eq([[":two", :all]])
      expect(arms(overloads, [one, const("a")])).to eq([[":rest", :all]])
      expect(arms(overloads, [one, one, one, const("a")])).to eq([[":rest", :all]])
      expect(arms(overloads, [one, one, one, one])).to eq([])
    end

    it "filters by the block, required or optional" do
      overloads = "() { () -> void } -> :required | () -> :without"
      expect(arms(overloads, [], block: true)).to eq([[":required", :all]])
      expect(arms(overloads, [])).to eq([[":without", :all]])
      optional = "(Integer) -> :without | (Integer) ?{ () -> void } -> :optional"
      expect(arms(optional, [const(1)], block: true)).to eq([[":optional", :all]])
      expect(arms("() ?{ () -> void } -> :optional | (Integer) -> :int", [])).to eq([[":optional", :all]])
      expect(arms("() { () -> void } -> :a | (Integer) { () -> void } -> :b", [])).to eq([])
    end

    it "ignores a block no admitted overload declares, as Ruby does" do
      overloads = "(Integer) -> :one | (Integer, Integer) { () -> void } -> :two"
      reached = walked(overloads, [const(1)], block: true)
      expect(OverloadReachWalk.arms(reached)).to eq([[":one", :all]])
      expect(OverloadReachWalk.block_params(reached)).to be_nil
    end

    # The block probe reads most calls through this shortcut, so it must answer what the walk does, or nothing.
    it "reads the one overload a block call without arguments reaches as the walk does" do
      blocks = { one: "() { (Integer) -> void } -> :a", opt: "(?Integer) ?{ (String) -> void } -> :b",
                 rest: "(*Integer) { (Symbol) -> void } -> :c", none: "() -> :d", req: "(Integer) { () -> void } -> :e",
                 trail: "(*Integer, String) { () -> void } -> :f", key: "(k: Integer) { () -> void } -> :g",
                 okey: "(?k: Integer) { () -> void } -> :h", any: "(?) -> :i" }
      answered = [1, 2, 3].flat_map { |size| blocks.keys.permutation(size).to_a }.count do |names|
        method = OverloadReachWalk.definition(blocks.values_at(*names).join(" | "))
        sole = described_class.sole_without_arguments(method)
        next if sole.nil?

        walked = described_class.reach(method, [], OverloadReachWalk.call(block: true))
        expect([walked.arms.map(&:overloads), walked.complete]).to eq([[[sole]], true]), names.inspect
      end
      expect(answered).to be > 100
    end

    it "leaves a call without arguments to the walk where no overload or several could take its block" do
      ["() -> :a", "(?) -> :a", "(Integer) { () -> void } -> :a | () -> :b",
       "() { (Integer) -> void } -> :a | () { (String) -> void } -> :b"].each do |source|
        expect(described_class.sole_without_arguments(OverloadReachWalk.definition(source))).to be_nil, source
      end
    end

    it "does not fall back to a blockless overload where a block overload is only refuted by type" do
      expect(arms("(Integer) { () -> void } -> :block | (String) -> :without", [const("a")], block: true)).to eq([])
    end

    it "skips an overload that requires a keyword the call does not pass" do
      overloads = "(Integer, k: Integer) -> :keyword | (Integer, ?j: Integer) -> :optional"
      expect(arms(overloads, [const(1)])).to eq([[":optional", :all]])
    end
  end

  describe "keyword and splat calls, undecided until slice S7" do
    let(:overloads) { "(a: Integer) -> :a | (b: Integer) -> :b | (Object) -> :object" }

    it "keeps the overloads the keys fit, and proves none of them" do
      expect(arms(overloads, [shape({ a: const(1) })], keywords: true)).to eq([[":a", :unknown], [":object", :unknown]])
      expect(returned(overloads, [shape({ a: const(1) })], keywords: true)).to eq("Dynamic[:a | :object]")
    end

    it "does not read a keyword's value" do
      expect(arms(overloads, [shape({ a: const("s") })], keywords: true)).to eq(
        [[":a", :unknown], [":object", :unknown]]
      )
    end

    it "reads the same hash as one more argument when it is no keyword hash" do
      expect(arms(overloads, [shape({ a: const(1) })])).to eq([[":object", :all]])
    end

    it "refutes a key only a known shape can refute" do
      keyword = "(a: Integer) -> :a | (a: Integer, b: Integer) -> :ab | (a: Integer, **Integer) -> :rest"
      args = { a: const(1), c: const(1) }
      expect(arms(keyword, [shape({ a: const(1) })], keywords: true)).to eq([[":a", :unknown], [":rest", :unknown]])
      expect(arms(keyword, [shape(args)], keywords: true)).to eq([[":rest", :unknown]])
      expect(arms(keyword, [shape(args, optional_keys: [:c])], keywords: true)).to eq(
        [[":a", :unknown], [":rest", :unknown]]
      )
      open_shape = shape({ a: const(1) }, extra_keys: :open)
      expect(arms(keyword, [open_shape], keywords: true).map(&:first)).to eq(%w[:a :ab :rest])
      expect(arms(keyword, [c.untyped], keywords: true).map(&:first)).to eq(%w[:a :ab :rest])
    end

    it "still reads the positional arguments beside a keyword hash" do
      mixed = "(Integer, k: Integer) -> :int | (String, k: Integer) -> :string"
      expect(arms(mixed, [const("a"), shape({ k: const(1) })], keywords: true)).to eq([[":string", :unknown]])
    end

    it "reads a hash that may be empty as no argument or one (#3721)" do
      overloads = "() -> :none | (int) -> :int"
      untyped_hash = nominal("Hash", [nominal("Symbol"), c.untyped])
      expect(arms(overloads, [untyped_hash], keywords: true)).to eq([[":none", :unknown]])
      expect(arms(overloads, [c.untyped], keywords: true)).to eq([[":none", :unknown], [":int", :unknown]])
      expect(arms(overloads, [shape({})], keywords: true)).to eq([[":none", :unknown]])
      optional = shape({ a: const(1) }, optional_keys: [:a])
      expect(arms(overloads, [optional], keywords: true)).to eq([[":none", :unknown]])
      expect(arms(overloads, [shape({ a: const(1) })], keywords: true)).to eq([])
    end

    it "keeps every overload some count of splatted elements fits" do
      splat = "() -> :none | (Integer) -> :one | (Integer, Integer) -> :two | (*Integer) -> :rest"
      expect(arms(splat, [c.untyped], splats: [0]).map(&:first)).to eq(%w[:none :one :two :rest])
      expect(arms(splat, [const("a"), c.untyped], splats: [1])).to eq(
        [[":one", :unknown], [":two", :unknown], [":rest", :unknown]]
      )
      expect(arms("(k: Integer) -> :k | (Integer) -> :one", [c.untyped], splats: [0]).map(&:first)).to eq(%w[:k :one])
    end
  end

  describe "ties" do
    it "reads a tie that differs only by nil as the other return, marked optimistic" do
      expect(returned("() -> String | () -> nil", [])).to eq("String!")
      expect(returned("() -> nil | () -> String", [])).to eq("String!")
      expect(returned("() -> String? | () -> String", [])).to eq("String!")
    end

    it "reads any other tie as Dynamic, and one return however often spelled as itself" do
      expect(returned("() -> String | () -> Integer", [])).to eq("Dynamic[Integer | String]")
      expect(returned("() -> String | () -> Integer?", [])).to eq("Dynamic[Integer | String | nil]")
      expect(returned("() -> String? | () -> String?", [])).to eq("String?")
      expect(returned("() -> bot | () -> nil", [])).to eq("Dynamic[nil]")
    end

    it "merges at the first member's position, adjacent or not" do
      expect(arms("(Integer) -> :a | (String) -> :b | (Integer) -> :c", [nominal("Object")])).to eq(
        [[":a & :c", :part], [":b", :part]]
      )
    end

    it "ignores parameter and type variable names, not bounds" do
      expect(arms("(Integer a) -> :a | (Integer b) -> :b", [const(1)])).to eq([[":a & :b", :all]])
      expect(arms("[T] (T) -> :a | [S] (S) -> :b", [const(1)])).to eq([[":a & :b", :all]])
      expect(arms("[T] (singleton(T)) -> :a | [S] (singleton(S)) -> :b", [c.singleton_of("Integer")])).to eq(
        [[":a & :b", :all]]
      )
      expect(arms("[T] (Integer) -> T | (Integer) -> :b", [const(1)])).to eq([["T & :b", :all]])
      expect(arms("[T < String] (T) -> :a | [T] (T) -> :b", [const(1)])).to eq([[":b", :all]])
      lower = "[T > Integer] (T) -> :a | [S > String] (S) -> :b"
      expect(arms(lower, [const(1)]).map(&:first)).to eq(%w[:a :b])
      recursive = "[T < Array[T]] (T) -> :a | [S < Array[S]] (S) -> :b"
      expect(arms(recursive, [c.untyped]).map(&:first)).to eq([":a & :b"])
    end

    it "tells the kinds of parameter apart" do
      trailing = "(Integer, *String, Symbol) -> :a | (Integer, *String, Float) -> :b"
      expect(arms(trailing, [const(1), const(:s)])).to eq([[":a", :all]])
      expect(arms("(Integer) -> :a | (?Integer) -> :b", [nominal("Numeric")])).to eq([[":a", :part], [":b", :part]])
      expect(arms("(Integer, ?k: Integer) -> :a | (Integer, ?j: Integer) -> :b", [nominal("Numeric")])).to eq(
        [[":a", :part], [":b", :part]]
      )
    end

    it "keeps parameters apart that a param override tells apart by name" do
      overloads = "(untyped id) -> :id | (untyped other) -> :other"
      expect(arms(overloads, [const(1)])).to eq([[":id & :other", :all]])
      expect(arms(overloads, [const(1)], annotations: ["rigor:v1:param: id non-empty-string"])).to eq(
        [[":id", :unknown], [":other", :all]]
      )
    end

    it "merges a required and an optional block, not a block and none" do
      block = "() { (Integer) -> void } -> :a | () ?{ (Integer) -> void } -> :b"
      expect(arms(block, [], block: true)).to eq([[":a & :b", :all]])
      expect(arms(block, [])).to eq([[":b", :all]])
      expect(arms("() ?{ () -> void } -> :a | () -> :b", [])).to eq([[":a", :all]])
    end

    it "never merges overloads of two declarations: the order is the precedence" do
      expect(arms(["(Integer) -> :late", "(Integer) -> :first"], [const(1)])).to eq([[":late", :all]])
      expect(arms(["(Integer) -> :late", "(Integer) -> :first"], [nominal("Numeric")])).to eq(
        [[":late", :part], [":first", :part]]
      )
    end

    it "binds a tie's block parameters only where its members agree" do
      expect(block_params("() { (Integer) -> void } -> :a | () { (String) -> void } -> :b", [], block: true)).to be_nil
      expect(block_params("() { (Integer) -> void } -> :a | () { (Integer) -> void } -> nil", [], block: true))
        .to eq(["Integer"])
    end

    it "carries a tie's mark and its doubt into a join with another arm" do
      arg = nominal("Object")
      expect(returned("(Integer) -> :a | (Integer) -> nil | (String) -> :b", [arg])).to eq(":a | :b!")
      expect(returned("(Integer) -> :a | (Integer) -> :c | (String) -> :b", [arg])).to eq("Dynamic[:a | :b | :c]")
    end
  end

  describe "argument lists" do
    let(:overloads) { "(Integer) -> :i | (Float) -> :f | (String) -> :s | (Symbol) -> :y" }

    def literals(count) = Rigor::Type::Combinator.union(*Array.new(count) { |value| const(value) })

    it "reads a union argument per member" do
      expect(arms(overloads, [c.union(nominal("Integer"), nominal("String"))])).to eq([[":i", :all], [":s", :all]])
      expect(returned(overloads, [c.union(nominal("Integer"), nominal("String"))])).to eq(":i | :s")
    end

    it "gives an arm its weakest verdict over the lists" do
      expect(arms("(Integer) -> :i | (String) -> :s", [c.union(nominal("Integer"), c.untyped)])).to eq(
        [[":i", :unknown], [":s", :unknown]]
      )
    end

    it "reads a union past the cap whole" do
      split = walked(overloads, [c.union(literals(7), const("a"))])
      expect(OverloadReachWalk.arms(split)).to eq([[":i", :all], [":s", :all]])
      expect(split.arms.first.argument_lists.size).to eq(7)
      whole = walked(overloads, [c.union(literals(8), const("a"))])
      expect(OverloadReachWalk.arms(whole)).to eq([[":i", :part], [":s", :part]])
      expect(whole.arms.map { |arm| arm.argument_lists.size }).to eq([1, 1])
    end

    it "answers one list past the cap however many arguments are unions" do
      wide = [literals(3)] * 12
      expect(described_class::ArgumentLists.of([literals(2)] * 3).size).to eq(8)
      expect(described_class::ArgumentLists.of([literals(3)] * 2).size).to eq(1)
      expect(described_class::ArgumentLists.of(wide).size).to eq(1)
      expect(arms("(*Integer) -> :i | (*Object) -> :o", wide)).to eq([[":i", :all]])
    end

    it "hands the caller the arguments each overload was reached with" do
      reached = walked(overloads, [c.union(nominal("Integer"), nominal("String"))])
      expect(reached.arms.map(&:argument_lists)).to eq([[[nominal("Integer")]], [[nominal("String")]]])
    end

    it "reads a Dynamic facet's members as gradual lists, and hands the caller the Dynamic" do
      arg = c.dynamic(c.union(nominal("Integer"), nominal("String")))
      reached = walked(overloads, [arg])
      expect(OverloadReachWalk.arms(reached)).to eq([[":i", :all], [":s", :all]])
      expect(OverloadReachWalk.returned(reached)).to eq("Dynamic[:i | :s]")
      expect(reached.arms.map(&:argument_lists)).to eq([[[arg]], [[arg]]])
      expect(walked("(Object) -> :o | () -> :none", [arg]).arms.map(&:argument_lists)).to eq([[[arg]]])
    end

    it "reads a facet inside a union argument per member too" do
      arg = c.union(nominal("Symbol"), c.dynamic(c.union(nominal("Integer"), nominal("String"))))
      expect(arms(overloads, [arg])).to eq([[":i", :all], [":s", :all], [":y", :all]])
      expect(returned(overloads, [arg])).to eq("Dynamic[:i | :s | :y]")
    end

    it "reads a one-member facet as that member" do
      expect(returned(overloads, [c.dynamic(nominal("String"))])).to eq(":s")
    end

    # `x + y` with `y` an `Integer | Rational` answers a `Dynamic[Integer]` that may hold a `Rational`.
    it "reads the walk's own Dynamic of an unmatched member back as the member that matched" do
      plus = "(Integer) -> Integer | (Float) -> Float"
      sum = walked(plus, [c.union(nominal("Integer"), nominal("Rational"))])
            .return_answer { |method_type, _| OverloadReachWalk.translate(method_type.type.return_type) }.type
      expect(sum).to eq(c.dynamic(nominal("Integer")))
      expect(returned(plus, [sum])).to eq("Integer")
    end

    it "reads a facet past the cap whole, still gradual" do
      arg = c.dynamic(c.union(literals(8), const("a")))
      expect(arms(overloads, [arg])).to eq([[":i", :part], [":s", :part]])
      expect(returned(overloads, [arg])).to eq("Dynamic[:i | :s]")
    end

    it "does not make a call gradual for an untyped argument every arm takes" do
      pair = "(untyped, Integer) -> :i | (untyped, String) -> :s"
      expect(returned(pair, [c.untyped, nominal("Object")])).to eq(":i | :s")
    end
  end

  describe "the priors" do
    let(:value_pinned) { "(nil) -> false | (interned) -> bool" }

    it "gives each row its reason, its fixture row and what removes it" do
      path = "../../../integration/fixtures/overload_reach/lib/overload_reach.rb"
      fixture = File.read(File.expand_path(path, __dir__))
      expect(described_class::Priors::ROWS.keys).to eq(%i[p1 p2 p3])
      described_class::Priors::ROWS.each_value do |row|
        expect(fixture).to include("# row: #{row.fetch(:fixture)}\n")
        expect(row.values_at(:reason, :removed_when)).to all(match(/\S{3}/))
      end
    end

    it "P1 drops a value-pinned arm an untyped argument gives no evidence for" do
      expect(arms(value_pinned, [c.untyped])).to eq([["bool", :unknown]])
      expect(arms("(:a | :b | nil) -> :pinned | (Integer) -> :i", [c.untyped])).to eq([[":i", :unknown]])
      expect(arms("(:a | Integer) -> :wide | (String) -> :s", [c.untyped]).map(&:first)).to eq(%w[:wide :s])
      expect(arms("(ReachTruth::flag?) -> :pinned | (Integer) -> :i", [c.untyped])).to eq([[":i", :unknown]])
      expect(arms("(ReachTruth::loop_a) -> :loop | (Integer) -> :i", [c.untyped]).map(&:first)).to eq(%w[:loop :i])
      expect(arms("(bool) -> :bool | (Integer) -> :i", [c.untyped])).to eq([[":i", :unknown]])
    end

    it "P1 keeps the arm where the argument says the value, or where no other arm is reached" do
      expect(arms(value_pinned, [c.union(c.untyped, const(nil))])).to eq([["false", :all], ["bool", :unknown]])
      expect(arms("(nil) -> :nil | (true) -> :true", [c.untyped]).map(&:first)).to eq(%w[:nil :true])
      # `**opts` may pass nothing, and the arm takes that.
      expect(arms("(?nil) -> :nil | (Integer) -> :i", [c.untyped], keywords: true).map(&:first)).to eq(%w[:nil :i])
    end

    it "P1 drops a tuple or record arm for an Array of unknown arity or a Hash of unknown keys" do
      array = nominal("Array", [nominal("Integer")])
      hash = nominal("Hash", [nominal("Symbol"), nominal("Integer")])
      tuple_arm = "([Integer, Integer]) -> :tuple | (Array[untyped]) -> :array"
      expect(arms(tuple_arm, [array])).to eq([[":array", :all]])
      expect(arms(tuple_arm, [animal("MyArr")])).to eq([[":array", :unknown]])
      expect(arms("({ a: Integer }) -> :record | (Hash[untyped, untyped]) -> :hash", [hash])).to eq([[":hash", :all]])
      expect(arms(tuple_arm, [c.tuple_of(const(1), const(2))])).to eq([[":tuple", :all]])
      expect(arms(tuple_arm, [c.tuple_of(const(1), c.untyped)]).map(&:first)).to eq(%w[:tuple :array])
      expect(arms(tuple_arm, [nominal("Object")]).map(&:first)).to eq(%w[:tuple :array])
    end

    it "P1 reads a param override's pinned type" do
      overloads = "(Integer id) -> :id | (Integer other) -> :other"
      note = ["rigor:v1:param: id int_mask[1, 2]"]
      expect(arms(overloads, [c.untyped], annotations: note)).to eq([[":other", :unknown]])
      expect(arms(overloads, [const(3)], annotations: note)).to eq([[":id", :all]])
      # An Integer is evidence, where an untyped argument is none.
      expect(arms(overloads, [nominal("Integer")], annotations: note)).to eq([[":id", :unknown], [":other", :all]])
    end

    it "P2 makes no list of a Dynamic facet's nil" do
      overloads = "(Integer) -> :i | (nil) -> :n"
      expect(arms(overloads, [c.dynamic(c.union(nominal("Integer"), const(nil)))])).to eq([[":i", :all]])
      expect(arms(overloads, [c.union(nominal("Integer"), const(nil))])).to eq([[":i", :all], [":n", :all]])
      expect(arms("(Integer) -> :i | (String) -> :s", [c.dynamic(const(nil))]).map(&:last).uniq).to eq([:unknown])
      # A facet that is only nil makes its list as given, and P1 does not read it as a bare Dynamic.
      expect(arms("(nil) -> :n | (String) -> :s", [c.dynamic(const(nil))]).map(&:first)).to eq(%w[:n :s])
      expect(arms("(nil) -> :n | (String) -> :s", [c.untyped]).map(&:first)).to eq(%w[:s])
    end

    it "P3 reads the receiver-affinity arm for a bot argument" do
      overloads = "(Float) -> Float | (Integer) -> Integer | (Numeric) -> Numeric"
      expect(arms(overloads, [c.bot], self_type: nominal("Integer"))).to eq([["Integer", :unknown]])
      expect(arms(overloads, [c.bot], self_type: nominal("String"))).to eq([["Float", :unknown]])
      expect(arms(overloads, [c.untyped], self_type: nominal("Integer")).size).to eq(3)
      expect(arms("(untyped) -> :any | (Integer) -> :i", [c.bot], self_type: nominal("Integer"))).to eq(
        [[":i", :unknown]]
      )
    end

    it "P1 drops its arm before P3 picks" do
      overloads = "(nil, Integer) -> :n | (Float, Integer) -> :f"
      expect(arms(overloads, [c.untyped, c.bot], self_type: nominal("Integer"))).to eq([[":f", :unknown]])
    end
  end

  describe "the S1 coordinator calls" do
    it "reads rand(n) as Dynamic: an Integer reaches ?0 only by its value" do
      rand = "(?0) -> Float | (int) -> Integer"
      expect(arms(rand, [nominal("Integer")])).to eq([["Float", :unknown], ["Integer", :all]])
      expect(returned(rand, [nominal("Integer")])).to eq("Dynamic[Float | Integer]")
      expect(returned(rand, [const(0)])).to eq("Float")
      expect(arms("(0 | String) -> :pinned | (Object) -> :o", [nominal("Integer")]).first).to eq([":pinned", :unknown])
      expect(arms("(0 | String) -> :pinned | (Object) -> :o", [nominal("Object")]).first).to eq([":pinned", :part])
    end

    # `Integer#-` with `bigdecimal` loaded. The overlap is real, and no ADR-140 prior drops it, so the walk
    # adds the arm. The held pin `integer_minus_numeric` has no BigDecimal: S3 must settle that before it reads this.
    it "reaches the BigDecimal arm for a Numeric, as a plain union" do
      environment = Rigor::Environment.new(rbs_loader: ReachTruth.loader(libraries: ["bigdecimal"]))
      definition = environment.rbs_loader.instance_method(class_name: "Integer", method_name: :-)
      call = OverloadReachWalk.call(self_type: nominal("Integer")).with(environment: environment)
      reached = described_class.reach(definition, [nominal("Numeric")], call)
      expect(OverloadReachWalk.arms(reached).map(&:last).uniq).to eq([:part])
      expect(OverloadReachWalk.returned(reached)).to eq("BigDecimal | Complex | Float | Integer | Rational")
    end
  end
end
