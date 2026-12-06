# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/param_overlap"

# ADR-140 WD1 G-R (#3790, slice S1): the oracle held to Ruby values. Each argument type carries sample values; the
# truth of a pair is whether the parameter takes every sample (`:all`), none (`:none`) or some (`:part`), by
# `ReachTruth.takes?` (`is_a?`, `==`, `respond_to?`). Over the whole product a proof must hold; over the pairs the
# oracle can decide from the RBS alone the verdict must equal the truth; the number it cannot decide is pinned.
module ReachTruthMatrix
  # The parameters: an RBS type source each; `:ghost` is `Uses#ghost`'s parameter, a stubbed name.
  PARAMS = (%w[untyped top bot Integer Float Numeric String Symbol Object Comparable Array[untyped] nil bool 1] +
            ['"a"'] +
            %w[:s int string _ToInt _ToStr Integer? Integer|String ReachTruth::Animal ReachTruth::Dog ReachTruth::Cat
               ReachTruth::MyNum ReachTruth::Walker singleton(Integer) singleton(ReachTruth::Dog)] +
            [:ghost]).freeze

  # A sample of each class's values. A wide class's samples span its subclasses.
  NARROW = {
    "Integer" => [1, 0, -5, 2**70],
    "Float" => [1.5, 0.0],
    "Rational" => [1r],
    "Numeric" => [1, 1.5, 1r, 1i, ReachTruth::MyNum.new],
    "String" => ["a", ""],
    "Symbol" => %i[s t],
    "Comparable" => [1, 1.5, "a", :s],
    "Range" => [1..2],
    "Array" => [[1], []],
    "ReachTruth::Animal" => [ReachTruth::Animal.new, ReachTruth::Dog.new, ReachTruth::Cat.new],
    "ReachTruth::Dog" => [ReachTruth::Dog.new],
    "ReachTruth::Cat" => [ReachTruth::Cat.new],
    "ReachTruth::MyNum" => [ReachTruth::MyNum.new]
  }.freeze
  # `Object`'s samples are every other argument's, so each `:part` against it has a witness on both sides.
  SAMPLES = NARROW.merge(
    "Object" => NARROW.values.flatten(1) + [Object.new, nil, true, Integer, ReachTruth::Dog]
  ).freeze

  # 30 parameters x 27 arguments. Review the clauses of {.undecided?} before moving this: a looser clause turns (b)
  # into (a).
  UNDECIDED = 186

  module_function

  # [label, carrier, samples, the Ruby class or module each member reads as (`[]` when none does)]
  def arguments
    c = Rigor::Type::Combinator
    constants = [1, 0, "a", :s, nil, true, 1.5].map { |v| ["Constant[#{v.inspect}]", c.constant_of(v), [v], [v.class]] }
    nominals = SAMPLES.map do |name, samples|
      ["Nominal[#{name}]", c.nominal_of(name), samples, [ReachTruth.ruby_constant(name)]]
    end
    singletons = %w[Integer ReachTruth::Dog].map do |name|
      ["Singleton[#{name}]", c.singleton_of(name), [ReachTruth.ruby_constant(name)], [Class]]
    end
    unions = [%w[Integer Float], %w[Integer String], %w[ReachTruth::Dog ReachTruth::Cat]].map do |names|
      [names.join("|"), c.union(*names.map { |n| c.nominal_of(n) }), names.flat_map { |n| SAMPLES[n] },
       names.map { |n| ReachTruth.ruby_constant(n) }]
    end
    constants + nominals + singletons + unions + [["IntegerRange[1..10]", c.integer_range(1, 10), [1, 10], []]]
  end

  def pairs(loader)
    context = Rigor::Inference::MethodDispatcher::ParamOverlap::Context.new(loader, nil, nil, nil, nil)
    PARAMS.flat_map do |source|
      rbs_type = source == :ghost ? ReachTruth.ghost_param(loader) : ReachTruth.param(source)
      arguments.map do |label, type, samples, classes|
        { param: source, rbs_type: rbs_type, arg: label, type: type, samples: samples, classes: classes,
          verdict: Rigor::Inference::MethodDispatcher::ParamOverlap.verdict(rbs_type, type, context),
          truth: source == :ghost ? nil : ReachTruth.truth(rbs_type, samples, loader) }
      end
    end
  end

  # The pairs the RBS alone cannot decide, so `:unknown` is the right answer whatever Ruby says.
  def undecided?(pair, loader)
    pair[:param] == :ghost || unread_argument?(pair) || module_not_included?(pair) ||
      class_object_at_value?(pair) || open_class_at_interface?(pair, loader) || raw_generic_at_parameterised?(pair)
  end

  # `IntegerRange` (no class), or a module `Nominal`.
  def unread_argument?(pair)
    pair[:classes].empty? || !pair[:classes].all?(Class)
  end

  # The parameter is or holds a module the argument's class does not include (#1351).
  def module_not_included?(pair)
    modules_in(pair[:rbs_type]).any? { |mod| pair[:classes].any? { |klass| !(klass <= mod) } } # rubocop:disable Style/InverseMethods
  end

  # A class object against a parameter that is neither a class nor a `singleton`.
  def class_object_at_value?(pair)
    rbs_type = pair[:rbs_type]
    pair[:type].is_a?(Rigor::Type::Singleton) &&
      !(rbs_type.is_a?(RBS::Types::ClassInstance) || rbs_type.is_a?(RBS::Types::ClassSingleton))
  end

  # A parameter holding an interface, or a `singleton`, against a project class or `Object`: a subclass the RBS
  # does not show may define the member.
  def open_class_at_interface?(pair, loader)
    rbs_type = pair[:rbs_type]
    (interface_inside?(rbs_type, loader) || rbs_type.is_a?(RBS::Types::ClassSingleton)) &&
      pair[:classes].any? { |klass| klass == Object || klass.name.start_with?("ReachTruth::") }
  end

  # A raw `Nominal[Array]` carries no element type; Acceptance answers `maybe` for it at `Array[untyped]`.
  def raw_generic_at_parameterised?(pair)
    rbs_type = pair[:rbs_type]
    type = pair[:type]
    type.is_a?(Rigor::Type::Nominal) && type.type_args.empty? &&
      rbs_type.is_a?(RBS::Types::ClassInstance) && !rbs_type.args.empty? &&
      pair[:classes].all? { |klass| klass <= ReachTruth.ruby_constant(rbs_type.name) }
  end

  def modules_in(rbs_type)
    case rbs_type
    when RBS::Types::ClassInstance
      constant = ReachTruth.ruby_constant(rbs_type.name)
      constant.instance_of?(Module) ? [constant] : []
    when RBS::Types::Union then rbs_type.types.flat_map { |member| modules_in(member) }
    else []
    end
  end

  def interface_inside?(rbs_type, loader)
    case rbs_type
    when RBS::Types::Interface then true
    when RBS::Types::Alias then interface_inside?(loader.expand_type_alias(rbs_type), loader)
    when RBS::Types::Union then rbs_type.types.any? { |member| interface_inside?(member, loader) }
    else false
    end
  end

  def describe(pair) = "#{pair[:param]} at #{pair[:arg]}: #{pair[:verdict]}, Ruby #{pair[:truth]}"
end

RSpec.describe "ParamOverlap against Ruby values" do
  let(:loader) { ReachTruth.shared_loader }
  let(:pairs) { ReachTruthMatrix.pairs(loader) }

  it "covers the product it claims" do
    expect(ReachTruthMatrix.arguments.size).to eq(27)
    expect(pairs.size).to eq(ReachTruthMatrix::PARAMS.size * 27)
  end

  it "(a) never proves what a sample refutes" do
    refuted = pairs.reject { |pair| pair[:param] == :ghost }.select do |pair|
      taken = pair[:samples].map { |value| ReachTruth.takes?(pair[:rbs_type], value, loader) }
      (pair[:verdict] == :all && !taken.all?) || (pair[:verdict] == :none && taken.any?)
    end
    expect(refuted.map { |pair| ReachTruthMatrix.describe(pair) }).to eq([])
  end

  it "answers :unknown for a stubbed name whatever the argument" do
    expect(pairs.select { |pair| pair[:param] == :ghost }.map { |pair| pair[:verdict] }.uniq).to eq([:unknown])
  end

  it "(b) answers the truth over every pair the RBS decides" do
    decided = pairs.reject { |pair| ReachTruthMatrix.undecided?(pair, loader) }
    wrong = decided.reject { |pair| pair[:verdict] == pair[:truth] }
    expect(wrong.map { |pair| ReachTruthMatrix.describe(pair) }).to eq([])
  end

  it "(c) leaves a pinned number of pairs undecided" do
    expect(pairs.count { |pair| ReachTruthMatrix.undecided?(pair, loader) }).to eq(ReachTruthMatrix::UNDECIDED)
  end
end
