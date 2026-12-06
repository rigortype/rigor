# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/param_overlap"

# ADR-140 WD1 (#3790, slice S1): the pair oracle's proof rows, one example per row of the S1 plan. "Predicts" names
# the `spec/integration/overload_reach_pins_spec.rb` row a later slice flips with it; nothing flips in S1, since no
# production code calls the oracle. Rows labelled FP guard pin an `:unknown` that keeps a later slice from proving
# `:none` or `:all` where Ruby disagrees.
RSpec.describe Rigor::Inference::MethodDispatcher::ParamOverlap do
  let(:c) { Rigor::Type::Combinator }
  let(:loader) { ReachTruth.shared_loader }
  let(:context) { described_class::Context.new(loader, nil, nil, nil, nil) }

  def verdict(source, arg, ctx = context, type_params = described_class::NO_TYPE_PARAMS)
    rbs_type = source.is_a?(String) ? ReachTruth.param(source) : source
    described_class.verdict(rbs_type, arg, ctx, type_params)
  end

  def nominal(name, args = []) = Rigor::Type::Combinator.nominal_of(name, type_args: args)
  def const(value) = Rigor::Type::Combinator.constant_of(value)
  def singleton(name) = Rigor::Type::Combinator.singleton_of(name)

  it "exports the verdict order, weakest first" do
    expect(described_class::VERDICTS).to eq(%i[none unknown part all])
  end

  it "row 1: untyped, top, void and boolish take every argument, gradual and bot included" do
    %w[untyped top void boolish].each do |source|
      [c.untyped, c.bot, nominal("Integer")].each { |arg| expect(verdict(source, arg)).to eq(:all), source }
    end
  end

  it "row 2: a leaf row reads a Dynamic or bot argument as no evidence" do
    expect(verdict("Integer", c.untyped)).to eq(:unknown)
    expect(verdict("Integer", c.bot)).to eq(:unknown)
  end

  it "rows 3-5: the class row orders the RBS hierarchy (predicts exact_second_arm, supertype_argument)" do
    expect(verdict("ReachTruth::Cat", nominal("ReachTruth::Cat"))).to eq(:all)
    expect(verdict("ReachTruth::Dog", nominal("ReachTruth::Cat"))).to eq(:none)
    expect(verdict("ReachTruth::Dog", nominal("ReachTruth::Animal"))).to eq(:part)
  end

  it "row 6 (FP guard): a stubbed or undeclared class name is never ordered" do
    ghost = ReachTruth.ghost_param(loader)
    expect(loader.synthesized_type_names).to include(ghost.name.to_s.delete_prefix("::"))
    expect(loader.class_ordering("Integer", ghost.name.to_s)).to eq(:disjoint)
    expect(verdict(ghost, nominal("Integer"))).to eq(:unknown)
    expect(verdict("::Nowhere", nominal("Integer"))).to eq(:unknown)
  end

  it "row 7 (FP guard, #1351): a module the argument's class does not include is never :none" do
    expect(verdict("ReachTruth::Walker", nominal("Integer"))).to eq(:unknown)
  end

  it "rows 8-9: a module in the RBS ancestors takes all; a class takes part of a module" do
    expect(verdict("Comparable", nominal("Integer"))).to eq(:all)
    expect(verdict("Integer", nominal("Comparable"))).to eq(:part)
  end

  it "rows 10-11: a superclass argument is :part, and an exact Constant of another class :none" do
    expect(verdict("Integer", nominal("Numeric"))).to eq(:part)
    expect(verdict("Integer", const(1.5))).to eq(:none)
    expect(verdict("ReachTruth::MyNum", const(1))).to eq(:none)
  end

  it "row 12 (FP guard): type arguments never exclude" do
    expect(verdict("Array[Integer]", nominal("Array", [nominal("String")]))).to eq(:unknown)
  end

  it "row 13 (FP guard): a gradual yes is no proof" do
    expect(verdict("Array[Integer]", nominal("Array", [nominal("Integer")]))).to eq(:all)
    expect(verdict("Array[Integer]", nominal("Array", [c.untyped]))).to eq(:unknown)
  end

  it "row 14 (FP guard): an interface inside the parameter withholds :all though Acceptance says yes" do
    arg = nominal("Array", [nominal("String")])
    translated = Rigor::Inference::RbsTypeTranslator.translate(ReachTruth.param("Array[int]"), alias_expander: loader)
    expect(translated.accepts(arg, mode: :gradual).yes?).to be(true)
    expect(verdict("Array[int]", arg)).to eq(:unknown)
  end

  it "row 15: an untyped type argument takes every element" do
    expect(verdict("Array[untyped]", nominal("Array", [nominal("String")]))).to eq(:all)
  end

  it "row 16: a literal parameter" do
    expect([const(1), const(2), const("a"), nominal("Integer"), nominal("String")].map { |arg| verdict("1", arg) })
      .to eq(%i[all none none part none])
  end

  it "row 17: nil and bool" do
    expect([const(nil), const(true), nominal("Integer")].map { |arg| verdict("nil", arg) }).to eq(%i[all none none])
    expect([const(nil), const(true), nominal("Integer")].map { |arg| verdict("bool", arg) }).to eq(%i[none all none])
  end

  it "row 18: int (predicts array_times_float; keeps array_index_range)" do
    args = [nominal("Integer"), nominal("Float"), nominal("Range", [nominal("Integer")])]
    expect(args.map { |arg| verdict("int", arg) }).to eq(%i[all all none])
  end

  it "row 19: string (keeps array_times_int; predicts spaceship_non_string)" do
    expect([nominal("Integer"), const(1), nominal("Float")].map { |arg| verdict("string", arg) })
      .to eq(%i[none none none])
  end

  it "row 20 (FP guard): Object is over the descendant limit, and a String is an Object" do
    expect(verdict("_ToStr", nominal("Object"))).to eq(:unknown)
  end

  it "row 21 (FP guard): a source reopen of a missing member withholds :none" do
    expect(verdict("_ToStr", nominal("Numeric"))).to eq(:none)
    reopened = described_class::Context.new(loader, nil, nil, nil, ->(_name, _member) { true })
    expect(verdict("_ToStr", nominal("Numeric"), reopened)).to eq(:unknown)
  end

  it "row 22 (FP guard): a dynamic responder withholds :none" do
    delegating = ReachTruth.loader(libraries: ["delegate"])
    ctx = described_class::Context.new(delegating, nil, nil, nil, nil)
    expect(delegating.core_or_stdlib_class?("SimpleDelegator")).to be(true)
    expect(verdict("_ToInt", nominal("SimpleDelegator"), ctx)).to eq(:unknown)
  end

  it "row 23 (FP guard): a project class against an interface, in both directions" do
    expect(verdict("_ToInt", nominal("ReachTruth::MyNum"))).to eq(:unknown)
    expect(verdict("_ToInt", nominal("ReachTruth::Dog"))).to eq(:unknown)
  end

  it "row 24 (FP guard): a module or a class object against an interface" do
    expect(verdict("_ToInt", nominal("Comparable"))).to eq(:unknown)
    expect(verdict("_ToInt", singleton("Integer"))).to eq(:unknown)
  end

  it "row 25: concrete interface type arguments withhold :all" do
    expect(verdict("_Each[Integer]", nominal("Array", [nominal("Integer")]))).to eq(:unknown)
  end

  it "row 26: a union argument splits before the parameter join" do
    expect(verdict("Integer | String", c.union(nominal("Integer"), nominal("String")))).to eq(:all)
    expect(verdict("Integer?", const(nil))).to eq(:all)
  end

  it "row 27: a union argument read whole (#2388)" do
    expect(verdict("Integer", c.union(nominal("Integer"), nominal("Float")))).to eq(:part)
    expect(verdict("Integer", c.union(nominal("Integer"), c.dynamic(nominal("String"))))).to eq(:unknown)
    expect(verdict("Integer", c.union(nominal("String"), nominal("Symbol")))).to eq(:none)
  end

  it "row 28: an intersection" do
    expect(verdict("Integer & Comparable", nominal("Integer"))).to eq(:all)
    expect(verdict("Integer & Comparable", nominal("String"))).to eq(:none)
  end

  it "row 29: a method type variable reads its upper bound (predicts bounded_variable, #3033)" do
    bounded, params = ReachTruth.method_param("[X < Numeric] (X) -> void")
    expect([nominal("String"), nominal("Integer")].map { |arg| verdict(bounded, arg, context, params) })
      .to eq(%i[none all])
    free, params = ReachTruth.method_param("[T] (T) -> void")
    expect([nominal("String"), nominal("Integer")].map { |arg| verdict(free, arg, context, params) }).to eq(%i[all all])
  end

  it "row 29: a method type variable with a lower bound is :unknown" do
    lower, params = ReachTruth.method_param("[X > Integer] (X) -> void")
    expect(verdict(lower, nominal("Integer"), context, params)).to eq(:unknown)
  end

  it "row 30: a class type variable reads its substitution; unbound, it takes all" do
    expect(verdict(ReachTruth.param("Elem", variables: [:Elem]), nominal("String"))).to eq(:all)
    bound = described_class::Context.new(loader, nil, nil, { Elem: nominal("Integer") }, nil)
    expect(verdict(ReachTruth.param("Elem", variables: [:Elem]), nominal("String"), bound)).to eq(:none)
  end

  it "row 31: singleton(C) (predicts singleton_second_arm, #2844)" do
    args = [singleton("ReachTruth::Cat"), singleton("ReachTruth::Dog"), singleton("ReachTruth::Animal"), const(1),
            nominal("String"), nominal("Object")]
    expect(args.map { |arg| verdict("singleton(ReachTruth::Dog)", arg) })
      .to eq(%i[none all part none none unknown])
  end

  it "row 31: singleton(T) over a method type variable reads its bound (#2828)" do
    free, params = ReachTruth.method_param("[T] (singleton(T)) -> void")
    expect(verdict(free, singleton("Integer"), context, params)).to eq(:all)
    bounded, params = ReachTruth.method_param("[T < ReachTruth::Animal] (singleton(T)) -> void")
    expect([singleton("ReachTruth::Dog"), singleton("Integer")].map { |arg| verdict(bounded, arg, context, params) })
      .to eq(%i[all none])
  end

  it "row 32: a class object is an instance of Class" do
    expect(%w[Object String Comparable].map { |source| verdict(source, singleton("Integer")) })
      .to eq(%i[all none unknown])
  end

  it "row 32: a module object is not an instance of Class, so it is never proven one" do
    expect(verdict("Class", singleton("Comparable"))).to eq(:unknown)
    expect(verdict("Class", singleton("Integer"))).to eq(:all)
  end

  it "row 33: self and instance read the receiver substitution" do
    integer = described_class::Context.new(loader, nominal("Integer"), nominal("Integer"), nil, nil)
    expect(verdict("self", nominal("Integer"), integer)).to eq(:all)
    expect(verdict("instance", nominal("Integer"), integer)).to eq(:all)
    expect(verdict("self", nominal("Integer"))).to eq(:unknown)
    expect(verdict("instance", nominal("Integer"))).to eq(:unknown)
  end

  it "row 33: a gradual substitution proves nothing" do
    gradual = described_class::Context.new(loader, c.dynamic(nominal("Integer")), nil, nil, nil)
    expect(verdict("self", nominal("String"), gradual)).to eq(:unknown)
  end

  it "row 34: a tuple parameter (#2428)" do
    expect(verdict("[Integer, String]", c.tuple_of(const(1), const("a")))).to eq(:all)
    expect(verdict("[Integer, String]", nominal("Array", [nominal("Integer")]))).to eq(:unknown)
    expect(verdict("[Integer, String]", nominal("String"))).to eq(:none)
  end

  it "row 35: proc and class are declared :unknown rows" do
    expect(verdict("^(Integer) -> void", nominal("Proc"))).to eq(:unknown)
    expect(verdict("class", singleton("Integer"))).to eq(:unknown)
  end

  it "row 36: a subclass is :all at its superclass (predicts affinity_object_arm)" do
    expect(verdict("ReachTruth::Animal", nominal("ReachTruth::Dog"))).to eq(:all)
  end

  it "row 37: carrier_verdict, the override row" do
    expect([const(1), nominal("String"), c.untyped, c.bot].map do |arg|
      described_class.carrier_verdict(nominal("Integer"), arg)
    end)
      .to eq(%i[all unknown unknown unknown])
  end

  it "bot as a parameter takes none of an argument with a class" do
    expect(verdict("bot", nominal("Integer"))).to eq(:none)
  end
end
