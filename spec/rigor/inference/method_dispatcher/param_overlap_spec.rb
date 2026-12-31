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
  # A reader for a project with no source, so a `:none` proof on a non-`Constant` argument is reachable.
  let(:context) { described_class::Context.new(loader, nil, nil, nil, ReachTruth::NO_SOURCE) }
  let(:no_reader) { described_class::Context.new(loader, nil, nil, nil, nil) }

  def with_vars(vars, self_type: nil)
    described_class::Context.new(loader, self_type, self_type, vars,
                                 ReachTruth::NO_SOURCE)
  end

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
    expect(verdict("String", nominal("Integer"))).to eq(:none)
    expect(verdict("ReachTruth::Dog", nominal("ReachTruth::Animal"))).to eq(:part)
  end

  it "rows 3-5: a project class is never proven apart, whatever its signature writes (amendment 2026-12-31)" do
    expect(verdict("ReachTruth::Dog", nominal("ReachTruth::Cat"))).to eq(:unknown)
    expect(verdict("Integer", nominal("ReachTruth::Animal"))).to eq(:unknown)
    expect(verdict("Random::Base", nominal("Random"))).to eq(:unknown)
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
    expect(verdict("ReachTruth::MyNum", const(1))).to eq(:unknown)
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

  it "row 20 (FP guard): a class over the descendant limit is never :none at an interface" do
    expect(loader.descendants_within("Exception", described_class::DESCENDANT_LIMIT)).to be_nil
    expect(verdict("_ToStr", nominal("Exception"))).to eq(:unknown)
    expect(verdict("_ToStr", nominal("Object"))).to eq(:unknown)
  end

  it "row 21 (FP guard): a source reopen of a missing member withholds :none" do
    expect(verdict("_ToStr", nominal("Numeric"))).to eq(:none)
    reopened = described_class::Context.new(loader, nil, nil, nil, ->(_name, _member) { true })
    expect(verdict("_ToStr", nominal("Numeric"), reopened)).to eq(:unknown)
  end

  it "row 21 (FP guard, review 5): the reader is asked for every RBS ancestor, modules included" do
    asked = []
    recording = described_class::Context.new(loader, nil, nil, nil, lambda { |name, member|
      asked << [name, member]
      false
    })
    expect(verdict("_ToStr", nominal("Numeric"), recording)).to eq(:none)
    ancestors = loader.instance_definition("Numeric").ancestors.ancestors.map { |a| a.name.to_s.delete_prefix("::") }
    expect(asked).to match_array(ancestors.map { |name| [name, :to_str] })
    expect(ancestors).to include("Numeric", "Comparable", "Kernel", "BasicObject")
    mixin = described_class::Context.new(loader, nil, nil, nil, ->(name, _member) { name == "Comparable" })
    expect(verdict("_ToStr", nominal("Numeric"), mixin)).to eq(:unknown)
  end

  it "row 21 (FP guard, review 5): with no reader, only a Constant is proven to lack a member" do
    expect(verdict("_ToStr", nominal("Numeric"), no_reader)).to eq(:unknown)
    expect(verdict("_ToStr", const(1), no_reader)).to eq(:none)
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

  it "row 30: a class type variable reads its substitution; unbound, it is :unknown (review 8)" do
    elem = ReachTruth.param("Elem", variables: [:Elem])
    expect(verdict(elem, nominal("String"))).to eq(:unknown)
    expect(verdict(elem, nominal("String"), with_vars({ Elem: nominal("Integer") }))).to eq(:none)
    expect(verdict(elem, nominal("String"), with_vars({ Elem: c.untyped }))).to eq(:all)
  end

  it "row 31: singleton(C) (predicts singleton_second_arm, #2844)" do
    args = [singleton("ReachTruth::Cat"), singleton("ReachTruth::Dog"), singleton("ReachTruth::Animal"), const(1),
            nominal("String"), nominal("Object")]
    expect(args.map { |arg| verdict("singleton(ReachTruth::Dog)", arg) })
      .to eq(%i[unknown all part none none unknown])
  end

  it "row 31: singleton(T) over a method type variable reads its bound (#2828)" do
    free, params = ReachTruth.method_param("[T] (singleton(T)) -> void")
    expect(verdict(free, singleton("Integer"), context, params)).to eq(:all)
    bounded, params = ReachTruth.method_param("[T < ReachTruth::Animal] (singleton(T)) -> void")
    expect([singleton("ReachTruth::Dog"), singleton("Integer")].map { |arg| verdict(bounded, arg, context, params) })
      .to eq(%i[all unknown])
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

  # The class row trusts these to keep their superclass whatever the project loads, so each must be there first.
  describe ".boot_class?" do
    # A default project's libraries, under which `Array`'s primary declaration is not the core one.
    let(:loader) { Rigor::Environment.for_project.rbs_loader }

    it "trusts no class a Ruby started without gems does not define" do
      names = loader.send(:env).class_decls.keys.map { |key| key.to_s.delete_prefix("::") }
      trusted = names.select { |name| described_class.boot_class?(name, loader) }
      script = <<~RUBY
        STDIN.read.split.each do |name|
          home = Object
          there = name.split("::").all? do |part|
            home.const_defined?(part, false) && !home.autoload?(part) && (home = home.const_get(part))
          end
          puts name unless there && home.is_a?(Class)
        end
      RUBY
      clean = { "RUBYOPT" => nil, "RUBYLIB" => nil }
      missing = IO.popen([clean, RbConfig.ruby, "--disable-gems", "-e", script], "r+") do |io|
        io.write(trusted.join("\n"))
        io.close_write
        io.read.split
      end

      expect(trusted).to include("Array", "Hash", "String", "Integer", "IO")
      expect(trusted).to include("Errno::EAGAIN")
      expect(trusted).not_to include("Logger", "StringIO", "Gem::Version")
      expect(missing).to eq([])
    end
  end

  describe "review 1 pins" do
    it "1: a Class or Module argument is never decided at an interface" do
      %w[_Exception _Reader _ToProc].each { |name| expect(loader.interface_method_names(name)).not_to be_nil, name }
      %w[Class Module].each do |klass|
        %w[_Exception _Reader _ToProc string int].each do |source|
          expect(verdict(source, nominal(klass))).to eq(:unknown), "#{source} at #{klass}"
        end
      end
    end

    it "2: singleton(M) of a module decides only equal names" do
      expect(verdict("singleton(Comparable)", singleton("Integer"))).to eq(:unknown)
      expect(verdict("singleton(Integer)", singleton("Comparable"))).to eq(:unknown)
      expect(verdict("singleton(Comparable)", singleton("Comparable"))).to eq(:all)
      module_self = with_vars(nil, self_type: singleton("Comparable"))
      expect(verdict("self", singleton("Integer"), module_self)).to eq(:unknown)
    end

    it "3: a class object the RBS does not declare as a class is read as no instance" do
      expect(verdict("Class", singleton("SrcOnlyMod"))).to eq(:unknown)
      expect(verdict("Object", singleton("SrcOnlyMod"))).to eq(:unknown)
      expect(verdict("Class", singleton(ReachTruth.ghost_param(loader).name.to_s.delete_prefix("::")))).to eq(:unknown)
    end

    it "4: self, instance, class and gradual class variables withhold :all at depth" do
      integer_self = with_vars(nil, self_type: nominal("Integer"))
      expect(verdict("Array[self]", nominal("Array", [nominal("Integer")]), integer_self)).to eq(:unknown)
      expect(verdict("Array[instance]", nominal("Array", [nominal("Integer")]), integer_self)).to eq(:unknown)
      expect(verdict("[self]", c.tuple_of(const(1)), integer_self)).to eq(:unknown)
      expect(verdict("Array[class]", nominal("Array", [singleton("Integer")]))).to eq(:unknown)
      array_elem = ReachTruth.param("Array[Elem]", variables: [:Elem])
      [c.dynamic(nominal("Integer")), c.union(nominal("Integer"), c.dynamic(nominal("String")))].each do |bound|
        expect(verdict(array_elem, nominal("Array", [nominal("Integer")]), with_vars({ Elem: bound }))).to eq(:unknown)
      end
      expect(verdict(array_elem, nominal("Array", [nominal("Integer")]))).to eq(:unknown)
      gradual_union = with_vars({ Elem: c.union(nominal("Integer"), c.dynamic(nominal("String"))) })
      expect(verdict(ReachTruth.param("Elem", variables: [:Elem]), nominal("Integer"), gradual_union)).to eq(:unknown)
    end

    it "6: a tuple parameter with an interface inside is never :all" do
      expect(verdict("[int]", c.tuple_of(const("a")))).to eq(:unknown)
    end

    it "6: a member missing from an interface outside core/ proves nothing, private or not" do
      expect(verdict("ReachTruth::_Puts", const(1))).to eq(:unknown)
      expect(verdict("_ToStr", const(1))).to eq(:none)
    end

    it "6: a literal takes only a Constant of its own class" do
      expect(verdict("1", const(1.0))).to eq(:none)
    end

    it "6: a declared descendant carrying the member withholds :none" do
      expect(verdict("_Range", nominal("Enumerator"))).to eq(:unknown)
      expect(verdict("_Range", nominal("Integer"))).to eq(:none)
    end

    it "6: a bounded method variable, an intersection or a proc inside the parameter withholds :all" do
      bounded, params = ReachTruth.method_param("[X < Numeric] (Array[X]) -> void")
      expect(verdict(bounded, nominal("Array", [nominal("String")]), context, params)).to eq(:unknown)
      expect(verdict("Array[Integer & Comparable]", nominal("Array", [nominal("Integer")]))).to eq(:unknown)
      expect(verdict("Array[^() -> void]", nominal("Array", [nominal("Proc")]))).to eq(:unknown)
    end

    it "6: a cyclic alias answers :unknown" do
      expect(verdict("ReachTruth::loop_a", nominal("Integer"))).to eq(:unknown)
    end

    it "7: a literal at a refinement that may exclude it is :unknown, not :part" do
      expect(verdict("0", c.integer_range(1, 10))).to eq(:unknown)
    end

    it "7: precision cost, labelled: a literal at its singleton class is :part though it takes all" do
      expect(verdict("nil", nominal("NilClass"))).to eq(:part)
    end

    it "9: a member RBS spells as returning bot is not proven present" do
      expect(verdict("Comparable::_CompareToZero", nominal("Complex"))).to eq(:unknown)
      expect(verdict("Time::_Timeout", nominal("Complex"))).to eq(:unknown)
      expect(verdict("Comparable::_CompareToZero", nominal("Integer"))).to eq(:all)
    end
  end

  describe "review 2 pins" do
    it "1: a class object's ancestors still prove :all, and only :none is withheld" do
      expect(verdict("_ToS", nominal("Object"))).to eq(:all)
      expect(verdict("_ToS", nominal("Class"))).to eq(:all)
      expect(verdict("_Exception", nominal("Class"))).to eq(:unknown)
    end

    it "2: a literal-shaped argument is never :part at a subclass of Array or Hash" do
      expect(verdict("ReachTruth::MyArr", c.tuple_of(const(1)))).to eq(:unknown)
      expect(verdict("ReachTruth::MyHash", c.hash_shape_of({ a: const(1) }))).to eq(:unknown)
      expect(verdict("ReachTruth::MyArr", nominal("Array"))).to eq(:part)
    end

    it "4: a descendant whose definition does not build may carry the member" do
      rbs = <<~RBS
        module Probe
          interface _Bit
            def bit_length: () -> Integer
          end

          class BrokenFloat < Float
            def bit_length: () -> Integer
            def bit_length: () -> String
          end
        end
      RBS
      broken = Rigor::Environment::RbsLoader.new(libraries: [], virtual_rbs: [["probe.rbs", rbs]])
      expect(broken.descendants_within("Float", described_class::DESCENDANT_LIMIT)).to eq(["Probe::BrokenFloat"])
      expect(broken.instance_definition("Probe::BrokenFloat")).to be_nil
      ctx = described_class::Context.new(broken, nil, nil, nil, ReachTruth::NO_SOURCE)
      expect(verdict("Probe::_Bit", nominal("Float"), ctx)).to eq(:unknown)
    end

    it "5: carrier_verdict proves nothing through a gradual parameter" do
      gradual = c.dynamic(nominal("Integer"))
      [gradual, c.union(nominal("Integer"), gradual), nominal("Array", [gradual])].each do |param|
        arg = param.is_a?(Rigor::Type::Nominal) ? nominal("Array", [nominal("Integer")]) : nominal("Integer")
        expect(described_class.carrier_verdict(param, arg)).to eq(:unknown), param.to_s
      end
    end
  end
end
