# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/param_overlap"

# ADR-140 WD1 (#3790, slice S1): each mutant is one edit to `param_overlap.rb` that weakens a proof row. The edited
# source is loaded as `ParamOverlapMutant`, and it must change at least one verdict of the G-R matrix
# (`ruby_truth_spec.rb`) or of the proof probes below; a mutant nothing notices means the specs do not check that
# row. The second half of slice S2, which gives the oracle its caller, moves these into
# `tool/dispatch_answer_census/mutants.rb` (decision D9).
module ParamOverlapMutants
  PATH = File.expand_path("../../../../../lib/rigor/inference/method_dispatcher/param_overlap.rb", __dir__)

  MUTANTS = [
    { id: "module_disjoint_none", rule: "the class row answers :none without confirming",
      find: "when :disjoint then context.apart?(param_name, arg_name) ? :none : :unknown",
      replace: "when :disjoint then :none" },
    { id: "stub_ordered", rule: "a stub name is ordered",
      find: Regexp.new('return :unknown if loader\.synthesized_type_names\.include\?\(param_name\) \|\|\n' \
                       '\s+loader\.synthesized_type_names\.include\?\(arg_name\)\n'),
      replace: "" },
    { id: "superclass_all", rule: ":superclass answers :all",
      find: "when :superclass then exact ? :none : :part", replace: "when :superclass then :all" },
    { id: "type_arguments_exclude", rule: "type arguments exclude",
      find: "argument.type) == :all ? :all : :unknown\n        end\n\n        def singleton_row",
      replace: "argument.type) == :all ? :all : :none\n        end\n\n        def singleton_row" },
    { id: "dynamic_leaf_all", rule: "a Dynamic leaf answers :all",
      find: "return :unknown unless class_evidence?(arg)", replace: "return :all unless class_evidence?(arg)" },
    { id: "literal_same_class_all", rule: "a literal's same class answers :all",
      find: "refinement?(argument.type) ? :unknown : :part", replace: ":all" },
    { id: "interface_any_class", rule: "the interface row drops core_or_stdlib_class?",
      find: /&&\n\s+loader\.core_or_stdlib_class\?\(argument\.name\)/, replace: "" },
    { id: "interface_any_interface", rule: "the interface row trusts an omission from a non-core interface",
      find: "loader.interface_declared_in_core?(interface.name.to_s) && ", replace: "" },
    { id: "interface_any_argument", rule: "the interface row trusts an omission from a non-boot class",
      find: " && boot_class?(argument.name, loader)\n", replace: "\n" },
    { id: "interface_no_responder_guard", rule: "the interface row drops the dynamic-responder guard",
      find: "&& !dynamic_responder?(definition, loader)", replace: "" },
    { id: "interface_no_descendant_guard", rule: "the interface row drops the descendant guard",
      find: "descendants = context.loader.descendants_within(argument.name, DESCENDANT_LIMIT)\n",
      replace: "return true\n" },
    { id: "union_param_every_member", rule: "param_join requires every member :all",
      find: "return :all if verdicts.include?(:all)", replace: "return :all if verdicts.all?(:all)" }
  ].freeze

  module_function

  def mutant_source(mutant)
    source = File.read(PATH)
    count = source.scan(mutant[:find]).size
    raise "#{mutant[:id]}: the anchor matches #{count} times" unless count == 1

    source.gsub(mutant[:find]) { mutant[:replace] }.sub(/module ParamOverlap\b/, "module ParamOverlapMutant")
  end

  # Fills `mutant_module`, which the example has stubbed in as `ParamOverlapMutant`, with the edited source.
  def load(mutant, mutant_module)
    eval(mutant_source(mutant), TOPLEVEL_BINDING, PATH) # rubocop:disable Security/Eval
    mutant_module
  end

  # Every verdict the mutants are read on: the G-R matrix, then proof rows it does not reach.
  def verdicts(oracle, loader)
    context = oracle::Context.new(loader, nil, nil, nil, ReachTruth::NO_SOURCE)
    matrix = ReachTruthMatrix::PARAMS.flat_map do |source|
      rbs_type = source == :ghost ? ReachTruth.ghost_param(loader) : ReachTruth.param(source)
      ReachTruthMatrix.arguments.map { |_, type, _, _| oracle.verdict(rbs_type, type, context) }
    end
    matrix + probes(oracle, loader)
  end

  def probes(oracle, loader)
    c = Rigor::Type::Combinator
    context = oracle::Context.new(loader, nil, nil, nil, ReachTruth::NO_SOURCE)
    delegating = ReachTruth.loader(libraries: ["delegate"])
    [
      oracle.verdict(ReachTruth.param("Integer"), c.untyped, context),
      oracle.verdict(ReachTruth.param("Array[Integer]"), c.nominal_of("Array", type_args: [c.nominal_of("String")]),
                     context),
      oracle.verdict(ReachTruth.param("_ToStr"), c.nominal_of("Exception"), context),
      oracle.verdict(ReachTruth.param("_ToInt"), c.nominal_of("SimpleDelegator"),
                     oracle::Context.new(delegating, nil, nil, nil, ReachTruth::NO_SOURCE)),
      oracle.verdict(ReachTruth.param("_ToInt"), c.nominal_of("String"),
                     oracle::Context.new(responding_loader, nil, nil, nil, ReachTruth::NO_SOURCE)),
      oracle.verdict(ReachTruth.param("ReachTruth::_Puts"), c.constant_of(1), context),
      oracle.verdict(ReachTruth.param("_ToStr"), c.nominal_of("StringScanner"),
                     oracle::Context.new(ReachTruth.loader(libraries: ["strscan"]), nil, nil, nil,
                                         ReachTruth::NO_SOURCE))
    ]
  end

  # A signature that reopens a core class with `method_missing`: the one way a boot class answers what it omits.
  def responding_loader
    dir = SpecTmpdir.suite_lifetime("reach-responder-")
    File.write(File.join(dir, "responder.rbs"),
               "class String\n  def method_missing: (Symbol, *untyped) -> untyped\nend\n")
    Rigor::Environment::RbsLoader.new(signature_paths: [dir], project_signature_paths: [dir])
  end
end

RSpec.describe "ParamOverlap mutants" do
  let(:loader) { ReachTruth.shared_loader }
  let(:original) { ParamOverlapMutants.verdicts(Rigor::Inference::MethodDispatcher::ParamOverlap, loader) }

  it "answers as the original for a neutral edit (the control)" do
    control = { id: "control", find: "VERDICTS = %i[none unknown part all].freeze",
                replace: "VERDICTS = %i[none unknown part all].freeze" }
    mutant_module = stub_const("Rigor::Inference::MethodDispatcher::ParamOverlapMutant", Module.new)
    expect(ParamOverlapMutants.verdicts(ParamOverlapMutants.load(control, mutant_module), loader)).to eq(original)
  end

  ParamOverlapMutants::MUTANTS.each do |mutant|
    it "notices #{mutant[:id]}: #{mutant[:rule]}" do
      mutant_module = stub_const("Rigor::Inference::MethodDispatcher::ParamOverlapMutant", Module.new)
      mutated = ParamOverlapMutants.verdicts(ParamOverlapMutants.load(mutant, mutant_module), loader)
      expect(mutated.size).to eq(original.size)
      expect(mutated).not_to eq(original)
    end
  end
end
