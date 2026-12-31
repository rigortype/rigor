# frozen_string_literal: true

require "rbs"

# ADR-140 WD1 (#3790, slice S1) — the fixture and the Ruby-value truth `ParamOverlap`'s specs read. The RBS below
# declares the `ReachTruth` classes, and the Ruby classes of the same names are their values, so a verdict can be
# checked against `is_a?`, `==` and `respond_to?` (G-R). Slice S2 reuses {.takes?} for reached arms.
module ReachTruth
  RBS_SOURCE = <<~RBS
    module ReachTruth
      class Animal
      end

      class Dog < Animal
      end

      class Cat < Animal
      end

      class MyNum < Numeric
      end

      module Walker
      end

      class Uses
        def ghost: (Ghost) -> void
      end

      class MyArr < Array[untyped]
      end

      class MyHash < Hash[untyped, untyped]
      end

      interface _Bit
        def bit_length: () -> Integer
      end

      interface _Puts
        def puts: (*untyped) -> nil
      end

      type flag = :on | :off
      type loop_a = loop_b
      type loop_b = loop_a
    end
  RBS

  # The fixture's values: empty, as the RBS declares them.
  # rubocop:disable Lint/EmptyClass
  class Animal; end
  class Dog < Animal; end
  class Cat < Animal; end
  class MyNum < Numeric; end
  # rubocop:enable Lint/EmptyClass
  module Walker; end

  module_function

  # A loader over the fixture. The fixture is a project signature directory, not `virtual_rbs:`: the loader stubs
  # an undeclared referenced name (`Ghost`) only for project signatures, so a virtual file would leave it unstubbed.
  def loader(libraries: [])
    dir = fixture_dir
    Rigor::Environment::RbsLoader.new(libraries: libraries, signature_paths: [dir], project_signature_paths: [dir])
  end

  # One loader over the fixture for the whole spec process; the oracle only reads it.
  def shared_loader
    @shared_loader ||= loader
  end

  # One directory for the whole spec process, released with the suite (`SpecTmpdir.suite_lifetime`).
  def fixture_dir
    @fixture_dir ||= SpecTmpdir.suite_lifetime("reach-truth-").tap do |dir|
      File.write(File.join(dir, "reach_truth.rbs"), RBS_SOURCE)
    end
  end

  # A source-definition reader for a project with no source: it defines nothing, on any class or its descendants.
  NO_SOURCE = ->(_name, _member) { false }

  # The parameter type `Uses#ghost` declares: a reference to the stubbed name.
  def ghost_param(loader)
    loader.instance_method(class_name: "ReachTruth::Uses", method_name: :ghost)
          .method_types.first.type.required_positionals.first.type
  end

  # A parameter type; `variables` names the class type variables the source spells (`Elem`).
  def param(source, variables: []) = RBS::Parser.parse_type(source, variables: variables)

  # The parameter of a one-parameter method type, with the method type's type parameters.
  def method_param(source)
    method_type = RBS::Parser.parse_method_type(source)
    [method_type.type.required_positionals.first.type, method_type.type_params]
  end

  # Whether the RBS parameter type `rbs_type` takes the Ruby value `value`.
  def takes?(rbs_type, value, loader)
    case rbs_type
    when RBS::Types::Bases::Any, RBS::Types::Bases::Top, RBS::Types::Bases::Void then true
    when RBS::Types::Bases::Bottom then false
    when RBS::Types::Bases::Nil then value.nil?
    when RBS::Types::Bases::Bool then [true, false].include?(value)
    when RBS::Types::Literal then value.instance_of?(rbs_type.literal.class) && value == rbs_type.literal
    when RBS::Types::Optional then value.nil? || takes?(rbs_type.type, value, loader)
    when RBS::Types::Union then rbs_type.types.any? { |member| takes?(member, value, loader) }
    when RBS::Types::Alias then takes?(loader.expand_type_alias(rbs_type), value, loader)
    else takes_named?(rbs_type, value, loader)
    end
  end

  def takes_named?(rbs_type, value, loader)
    case rbs_type
    when RBS::Types::ClassInstance then value.is_a?(ruby_constant(rbs_type.name))
    # A class object is of type `singleton(C)` when its singleton class is C's or below it; an included module
    # is not in a singleton ancestry (`Integer <= Comparable`, but `Integer` is no `singleton(Comparable)`).
    when RBS::Types::ClassSingleton
      value.is_a?(Module) && value.singleton_class <= ruby_constant(rbs_type.name).singleton_class
    when RBS::Types::Interface
      loader.interface_method_names(rbs_type.name.to_s).all? { |member| value.respond_to?(member) }
    else raise ArgumentError, "no truth for #{rbs_type}"
    end
  end

  def ruby_constant(type_name) = Object.const_get(type_name.to_s.delete_prefix("::"))

  # G-R's truth for a parameter against a list of sample values.
  def truth(rbs_type, samples, loader)
    taken = samples.map { |value| takes?(rbs_type, value, loader) }
    return :all if taken.all?
    return :none if taken.none?

    :part
  end
end

# G-R's product (`spec/rigor/inference/method_dispatcher/param_overlap/ruby_truth_spec.rb`), shared with the mutant
# spec beside it, which reads the same matrix.
module ReachTruthMatrix
  # The parameters: an RBS type source each; `:ghost` is `Uses#ghost`'s parameter, a stubbed name.
  PARAMS = (%w[untyped top bot Integer Float Numeric String Symbol Object Comparable Array[untyped] nil bool 1] +
            ['"a"'] +
            %w[:s int string _ToInt _ToStr Integer? Integer|String ReachTruth::Animal ReachTruth::Dog ReachTruth::Cat
               ReachTruth::MyNum ReachTruth::Walker singleton(Integer) singleton(ReachTruth::Dog)
               singleton(Comparable)] +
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

  # 31 parameters x 28 arguments. Review the clauses of {.undecided?} before moving this: a looser clause turns (b)
  # into (a).
  UNDECIDED = 423

  module_function

  # [label, carrier, samples, the Ruby class or module each member reads as (`[]` when none does)]
  def arguments
    c = Rigor::Type::Combinator
    constants = [1, 0, "a", :s, nil, true, 1.5].map { |v| ["Constant[#{v.inspect}]", c.constant_of(v), [v], [v.class]] }
    nominals = SAMPLES.map do |name, samples|
      ["Nominal[#{name}]", c.nominal_of(name), samples, [ReachTruth.ruby_constant(name)]]
    end
    singletons = %w[Integer ReachTruth::Dog Comparable].map do |name|
      constant = ReachTruth.ruby_constant(name)
      ["Singleton[#{name}]", c.singleton_of(name), [constant], [constant.class]]
    end
    unions = [%w[Integer Float], %w[Integer String], %w[ReachTruth::Dog ReachTruth::Cat]].map do |names|
      [names.join("|"), c.union(*names.map { |n| c.nominal_of(n) }), names.flat_map { |n| SAMPLES[n] },
       names.map { |n| ReachTruth.ruby_constant(n) }]
    end
    constants + nominals + singletons + unions + [["IntegerRange[1..10]", c.integer_range(1, 10), [1, 10], []]]
  end

  def pairs(loader)
    context = Rigor::Inference::MethodDispatcher::ParamOverlap::Context.new(loader, nil, nil, nil, ReachTruth::NO_SOURCE)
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
      class_object_at_value?(pair) || open_class_at_interface?(pair, loader) || raw_generic_at_parameterised?(pair) ||
      module_object?(pair) || project_class_apart?(pair)
  end

  # ADR-140's amendment 2026-12-31: only core classes are proven apart, so a project class is not, and neither is a pair
  # Ruby calls `:none`, or a union argument it calls `:part`, that names one.
  def project_class_apart?(pair)
    return false unless pair[:truth] == :none || (pair[:truth] == :part && pair[:classes].size > 1)

    pair[:arg].include?("ReachTruth::") || pair[:param].to_s.include?("ReachTruth::")
  end

  # A module object, or a `singleton` of a module: a singleton ancestry holds no included module, so only equal
  # names are decided, and a module object is read as no instance of anything.
  def module_object?(pair)
    rbs_type = pair[:rbs_type]
    module_param = rbs_type.is_a?(RBS::Types::ClassSingleton) && !ReachTruth.ruby_constant(rbs_type.name).is_a?(Class)
    module_arg = pair[:type].is_a?(Rigor::Type::Singleton) && pair[:classes] == [Module]
    return false unless module_param || module_arg

    !(rbs_type.is_a?(RBS::Types::ClassSingleton) && pair[:type].is_a?(Rigor::Type::Singleton) &&
      rbs_type.name.to_s.delete_prefix("::") == pair[:type].class_name)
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
