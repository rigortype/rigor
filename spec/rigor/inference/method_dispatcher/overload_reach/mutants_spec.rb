# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/overload_reach"
require_relative "../../../../support/overload_reach_walk"

# ADR-140 WD2 to WD4 (#3790, slice S2): each mutant is one edit to the walk's files that breaks a rule of the walk, the
# ties or the priors. The edited sources are loaded as `OverloadReachMutant`, and at least one probe below must answer
# differently; a mutant nothing notices means the specs do not check that rule. The walk has no caller, so a signature
# in `tool/dispatch_answer_census/mutants.rb` would be empty; the rows move there with the wiring.
module OverloadReachMutants
  DIRECTORY = File.expand_path("../../../../../lib/rigor/inference/method_dispatcher", __dir__)
  # In load order, the entry last: its requires are dropped.
  FILES = %w[overload_reach/pinned_parameter overload_reach/priors overload_reach/argument_lists overload_reach/arms
             overload_reach/call_shape overload_reach/coverage overload_reach/reached overload_reach].freeze

  MUTANTS = [
    { id: "no_cut", rule: "an :all arm does not end the walk",
      find: "break if step.verdict == :all && !bottom", replace: "" },
    { id: "part_cuts", rule: "a :part arm ends the walk",
      find: "break if step.verdict == :all && !bottom", replace: "break if %i[all part].include?(step.verdict)" },
    { id: "unknown_dropped", rule: "an :unknown arm is not reached",
      find: "next if step.verdict == :none\n", replace: "next if %i[none unknown].include?(step.verdict)\n" },
    { id: "strongest_pair", rule: "an arm is as strong as its strongest pair",
      find: "min_by { |pair| strength(pair) } || :all", replace: "max_by { |pair| strength(pair) } || :all" },
    { id: "uncertain_shape_proves", rule: "a keyword or splat binding proves :all",
      find: "verdict = arm.shape.certain ? bound.first.verdict : :unknown",
      replace: "verdict = bound.first.verdict" },
    { id: "value_dependent_part", rule: "a class argument at a literal stays :part",
      find: "PinnedParameter.value_dependent?(param.type, read, reading.context, type_params) ? :unknown : :part",
      replace: ":part" },
    { id: "ties_unmerged", rule: "ties are not merged",
      find: "[type_def.member.__id__,", replace: "[type_def.__id__," },
    { id: "ties_across_declarations", rule: "overloads of two declarations merge",
      find: "[type_def.member.__id__,", replace: "[nil," },
    { id: "tie_ignores_block", rule: "a block and a blockless overload merge",
      find: "type_def.type.block.nil?, ", replace: "" },
    { id: "tie_by_bounds", rule: "a tie ignores type variable bounds",
      find: "[places, bounds(method_type.type_params, mentioned)]", replace: "places" },
    { id: "nil_tie_joined", rule: "a nil-only tie is an ordinary tie",
      find: "if present.size == 1 && !present.first.is_a?(Type::Bot)", replace: "if false" },
    { id: "nil_tie_unmarked", rule: "a nil-only tie loses its optimistic mark",
      find: "return new(present.first, true, false)", replace: "return new(present.first, false, false)" },
    { id: "tie_plain", rule: "any other tie joins plainly",
      find: "new(Type::Combinator.union(*types), false, true)",
      replace: "new(Type::Combinator.union(*types), false, false)" },
    { id: "unknown_joins_plainly", rule: "an :unknown reach joins plainly",
      find: "(gradual || arms.any? { |arm| arm.verdict == :unknown })", replace: "gradual" },
    { id: "facet_joins_plainly", rule: "a facet's lists join plainly",
      find: "(gradual || arms.any?", replace: "(arms.any?" },
    { id: "unmatched_list_ignored", rule: "a list no arm takes is ignored",
      find: "lists.zip(walks).all? {", replace: "lists.zip(walks).any? {" },
    { id: "whole_list_complete", rule: "a list read whole that reaches an arm is taken",
      find: "return true if bindings.any? { |found| covers?(found) }", replace: "return true if bindings.any?" },
    { id: "whole_list_by_member", rule: "a member some arm takes proves every combination with it",
      find: "position == index ? verdicts[member] != :none : verdicts.none?(:none)",
      replace: "position == index ? verdicts[member] != :none : index || verdicts.none?(:none)" },
    { id: "whole_list_undecided", rule: "a list read whole is never proven",
      find: "list.each_with_index.any? do", replace: "[].each_with_index.any? do" },
    { id: "whole_list_priors", rule: "the priors read a list read whole",
      find: "return steps if list.any?(&:whole?)", replace: "" },
    { id: "whole_list_part", rule: "an undecided member leaves a whole argument :part",
      find: "verdicts.include?(:unknown) ? :unknown : :part", replace: ":part" },
    { id: "block_first_arm", rule: "the block answer is the first arm's",
      find: "answers.first if answers.all? { |answer| VaryingBlockSupply.agree?(answer, answers.first) }",
      replace: "answers.first" },
    { id: "no_cap", rule: "argument lists are not capped",
      find: "count * members.size } > CAP", replace: "count * members.size } > 1000" },
    { id: "required_block_kept", rule: "a call without a block reaches a required-block overload",
      find: "fitting.reject { |type_def, _| type_def.type.block&.required }", replace: "fitting" },
    { id: "block_not_engaged", rule: "a call with a block reaches blockless overloads",
      find: "engaging.empty? ? fitting : engaging", replace: "fitting" },
    { id: "p1_dropped", rule: "P1 drops nothing",
      find: "evidenced.empty? ? steps : evidenced", replace: "steps" },
    { id: "p1_drops_all", rule: "P1 drops the only arm reached",
      find: "evidenced.empty? ? steps : evidenced", replace: "evidenced" },
    { id: "p1_no_shape", rule: "P1 reads no unread Array or Hash",
      find: "Type::Combinator.untyped?(read) || PinnedParameter.unread_shape?(param.type, read, loader)",
      replace: "Type::Combinator.untyped?(read)" },
    { id: "p2_dropped", rule: "P2 keeps a facet's nil",
      find: "members.reject { |member| KeywordArguments.nil_member?(member) }\n\n", replace: "members\n\n" },
    { id: "p3_dropped", rule: "P3 picks nothing",
      find: "bottom ? Priors.bottom_pick(steps, reading.call) : steps", replace: "steps" },
    { id: "p3_first", rule: "P3 picks the first arm in declared order",
      find: "self_type: call.self_type, environment: call.environment",
      replace: "self_type: call.self_type, environment: nil" }
  ].freeze

  NAMES = { i: "Integer", s: "String", n: "Numeric", o: "Object" }.freeze

  module_function

  # Evaluates the edited sources; the example has stubbed the `OverloadReachMutant` constant, so they fill it.
  def load(mutant)
    sources = FILES.to_h { |file| [file, File.read(File.join(DIRECTORY, "#{file}.rb"))] }
    count = sources.values.sum { |source| source.scan(mutant[:find]).size }
    raise "#{mutant[:id]}: the anchor matches #{count} times" unless count == 1

    sources.each do |file, source|
      edited = source.gsub(mutant[:find]) { mutant[:replace] }
      code = edited.gsub(/^require.*\n/, "").gsub(/\bOverloadReach\b/, "OverloadReachMutant")
      eval(code, TOPLEVEL_BINDING, File.join(DIRECTORY, "#{file}.rb")) # rubocop:disable Security/Eval
    end
  end

  # `[declarations, arguments, call keywords]` for each probe, every one of which the walk's own spec explains.
  def probes
    c = Rigor::Type::Combinator
    i, s, n, o = NAMES.values.map { |name| c.nominal_of(name) }
    array = c.nominal_of("Array", type_args: [i])
    keyword = Rigor::Type::HashShape.new({ a: i })
    [
      ["(Integer) { (Integer) -> void } -> :i | (String) { (String) -> void } -> :s", [c.untyped], { block: true }],
      ["(Integer) { (Integer) -> void } -> :i | (String) { (String) -> void } -> :s", [i], { block: true }],
      ["(Integer) { (Integer) -> void } -> :i | (Float) -> :f", [c.union(i, s)], { block: true }],
      ["(Integer) { (Integer) -> void } -> :i | (Integer) -> :f", [n], { block: true }],
      ["(Integer) -> :i | (Object) -> :o", [i], {}], ["(Integer) -> :i | (Float) -> :f", [n], {}],
      ["(Integer, String) -> :i | (Integer, Object) -> :o", [i, o], {}],
      ["(Integer, String) -> :i | (Object, Object) -> :o", [n, s], {}],
      ["(Object) -> :o | (a: Integer) -> :a", [keyword], { keywords: true }],
      ["(?0) -> Float | (int) -> Integer", [i], {}],
      ["() -> String | () -> Integer", [], {}], ["() -> String | () -> nil", [], {}],
      [["(Integer) -> :late", "(Integer) -> :first"], [n], {}],
      ["() ?{ () -> void } -> :a | () -> :b", [], {}], ["() { () -> void } -> :a | () -> :b", [], {}],
      ["[T < String] (T) -> :a | [T] (T) -> :b", [i], {}],
      ["(Integer) -> :i | (String) -> :s", [c.dynamic(c.union(i, s))], {}],
      ["(Integer) -> :i | (String) -> :s", [c.dynamic(c.union(i, c.constant_of(nil)))], {}],
      ["(*Integer) -> :i | (*Object) -> :o", [c.union(i, s)] * 4, {}],
      ["(nil) -> false | (interned) -> bool", [c.untyped], {}], ["(nil) -> :n | (true) -> :t", [c.untyped], {}],
      ["([Integer, Integer]) -> :t | (Array[Integer]) -> :a", [array], {}],
      ["(Float) -> Float | (Integer) -> Integer", [c.bot], { self_type: i }]
    ]
  end

  # Probes past the cap, where the arguments are read whole.
  def whole_probes
    c = Rigor::Type::Combinator
    i = c.nominal_of("Integer")
    s = c.nominal_of("String")
    symbols = %i[a b c d e f g h].map { |name| c.constant_of(name) }
    [
      ["(Integer) { (Integer) -> void } -> :i | (Float) -> :f", [c.union(i, *symbols)], { block: true }],
      ["(Integer) -> :i | (Symbol) -> :y", [c.union(i, *symbols)], {}],
      ["(Integer, String) -> :a | (String, Integer) -> :b", [c.union(i, s, *symbols)] * 2, {}],
      ["(Integer, Symbol) -> :a | (Symbol, Integer) -> :b", [c.union(i, *symbols)] * 2, {}],
      ["(nil, Integer) -> :a | (Object, Symbol) -> :b", [c.untyped, c.union(i, *symbols)], {}],
      ["(0 | Symbol) -> :a | (Object) -> :b", [c.union(i, *symbols)], {}]
    ]
  end

  def answers(walk)
    (probes + whole_probes).map do |declarations, args, site|
      call = OverloadReachWalk.call(**site)
      # The edited copy reads the same call through its own `Call`.
      call = walk::Call.new(**call.to_h)
      reached = walk.reach(OverloadReachWalk.definition(*Array(declarations)), args, call)
      [OverloadReachWalk.arms(reached), reached.arms.map { |arm| arm.argument_lists.size },
       OverloadReachWalk.returned(reached), OverloadReachWalk.block_params(reached)]
    end
  end
end

RSpec.describe "OverloadReach mutants" do
  let(:original) { OverloadReachMutants.answers(Rigor::Inference::MethodDispatcher::OverloadReach) }

  def mutated(mutant)
    edited = stub_const("Rigor::Inference::MethodDispatcher::OverloadReachMutant", Module.new)
    OverloadReachMutants.load(mutant)
    OverloadReachMutants.answers(edited)
  end

  it "answers as the original for a neutral edit (the control)" do
    expect(mutated({ id: "control", find: "CAP = 8\n", replace: "CAP = 8\n" })).to eq(original)
  end

  OverloadReachMutants::MUTANTS.each do |mutant|
    it "notices #{mutant[:id]}: #{mutant[:rule]}" do
      expect(mutated(mutant)).not_to eq(original)
    end
  end
end
