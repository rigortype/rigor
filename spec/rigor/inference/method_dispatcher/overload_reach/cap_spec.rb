# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/overload_reach"
require_relative "../../../../support/overload_reach_walk"

# ADR-140 WD1 (#3790, slice S2): past the cap the arguments are read whole, as one list, and that reading must not
# answer less than the lists it stands for. Widening an argument never narrows the answer: no reached arm is lost, a
# `Dynamic` return does not turn plain, and no block parameter binds that did not.
module OverloadReachCap
  PARAMS = (%w[Integer Float Numeric String Symbol Object nil bool 0 1 int Integer? Integer|String 0|String
               ReachTruth::Animal ReachTruth::Dog ReachTruth::Cat ReachTruth::MyNum ReachTruth::Walker Array[untyped]
               untyped] + ['"a"', ":s", "[Integer, Integer]"]).freeze

  module_function

  def members
    c = Rigor::Type::Combinator
    names = %w[Integer Float String Symbol Object Numeric ReachTruth::Dog ReachTruth::Cat ReachTruth::Animal
               ReachTruth::MyNum]
    names.map { |name| c.nominal_of(name) } + [1, "a", nil, true].map { |value| c.constant_of(value) } +
      [c.nominal_of("Array", type_args: [c.nominal_of("Integer")]), c.tuple_of(c.constant_of(1), c.constant_of(2))]
  end

  # `count` seeded `[declaration, arguments]` pairs.
  def calls(count)
    rng = Random.new(3984)
    Array.new(count) do
      arity = rng.rand(1..3)
      [declaration(arity, rng), Array.new(arity) { argument(rng) }]
    end
  end

  def argument(rng)
    c = Rigor::Type::Combinator
    integer, _, string = members
    singles = members + [c.untyped, c.bot, c.dynamic(c.union(integer, string)), c.dynamic(integer)]
    return singles.sample(random: rng) if rng.rand < 0.3

    union = c.union(*members.sample(rng.rand(2..10), random: rng))
    rng.rand < 0.2 ? c.dynamic(union) : union
  end

  def declaration(arity, rng)
    Array.new(rng.rand(2..4)) do |index|
      params = Array.new(arity) { PARAMS.sample(random: rng) }
      "(#{params.join(', ')}) { (#{index.even? ? 'Integer' : 'String'}) -> void } -> :r#{index}"
    end.join(" | ")
  end

  def walked(declaration, args)
    call = OverloadReachWalk.call(self_type: Rigor::Type::Combinator.nominal_of("Integer"), block: true)
    OverloadReachWalk.walk.reach(OverloadReachWalk.definition(declaration), args, call)
  end

  # What `whole` answers less than `split`.
  def narrowed(split, whole)
    lost = OverloadReachWalk.arms(split).map(&:first) - OverloadReachWalk.arms(whole).map(&:first)
    plain = !gradual?(OverloadReachWalk.returned(whole)) && gradual?(OverloadReachWalk.returned(split))
    bound = OverloadReachWalk.block_params(whole)
    [("loses #{lost}" unless lost.empty?), ("answers plainly" if plain),
     ("binds #{bound}" if bound && bound != OverloadReachWalk.block_params(split))].compact
  end

  # A declined return is as wide as a `Dynamic`.
  def gradual?(returned) = returned.nil? || returned.start_with?("Dynamic")
end

RSpec.describe "OverloadReach past the cap" do
  let(:c) { Rigor::Type::Combinator }
  let(:integer) { c.nominal_of("Integer") }
  let(:lists) { Rigor::Inference::MethodDispatcher::OverloadReach::ArgumentLists }

  def answers(reached)
    [OverloadReachWalk.arms(reached).map(&:first), OverloadReachWalk.returned(reached),
     OverloadReachWalk.block_params(reached)]
  end

  def symbols(count) = Array.new(count) { |index| c.constant_of(:"s#{index}") }

  # `[lists, answers]` for the declaration at `base` joined with `count` symbols, the other arguments before it.
  def widened(declaration, base, count, others: [])
    args = others + [c.union(*base, *symbols(count))]
    [lists.of(args).size, answers(OverloadReachCap.walked(declaration, args))]
  end

  it "keeps the arm P1 drops from a list of its own only" do
    overloads = "(nil, Integer) { (Integer) -> void } -> :a | (Object, Symbol) { (String) -> void } -> :b"
    both = [%w[:a :b], "Dynamic[:a | :b]", nil]
    expect(widened(overloads, [integer], 7, others: [c.untyped])).to eq([8, both])
    expect(widened(overloads, [integer], 8, others: [c.untyped])).to eq([1, both])
  end

  it "keeps showing a member no arm takes" do
    overloads = "(Integer) { (Integer) -> void } -> Integer | (Float) { (Integer) -> void } -> Float"
    numbers = [integer, c.nominal_of("Float")]
    shown = [%w[Integer Float], "Dynamic[Float | Integer]", nil]
    expect(widened(overloads, numbers, 6)).to eq([8, shown])
    expect(widened(overloads, numbers, 7)).to eq([1, shown])
  end

  it "stays plain, and binds, where every member is taken" do
    overloads = "(Integer) { (Integer) -> void } -> :i | (Symbol) { (Integer) -> void } -> :y"
    expect(widened(overloads, [integer], 8)).to eq([1, [%w[:i :y], ":i | :y", ["Integer"]]])
    expect(widened("(Integer, Symbol) { (Integer) -> void } -> :a | (Integer, Integer) { (Integer) -> void } -> :b",
                   [integer], 8, others: [integer])).to eq([1, [%w[:a :b], ":a | :b", ["Integer"]]])
  end

  it "counts an argument taken where one of the arm's bindings takes it" do
    # `**opts` that may be empty binds the optional parameter or none, and an arm with no parameter takes the call.
    call = OverloadReachWalk.call(block: true, keywords: true)
    definition = OverloadReachWalk.definition("(?Integer) { (Integer) -> void } -> :i")
    reached = OverloadReachWalk.walk.reach(definition, [c.union(integer, *symbols(8))], call)
    expect(OverloadReachWalk.block_params(reached)).to eq(["Integer"])
  end

  it "reads each member taken as no proof where two arguments are read whole" do
    crossed = "(Integer, Symbol) { (Integer) -> void } -> :a | (Symbol, Integer) { (Integer) -> void } -> :b"
    wide = c.union(integer, *symbols(8))
    # Neither arm takes two Integers.
    expect(answers(OverloadReachCap.walked(crossed, [wide, wide]))).to eq([%w[:a :b], "Dynamic[:a | :b]", nil])
    # These arms do, with the two above, but the proof would have to spell both arguments out.
    closed = "#{crossed} | (Integer, Integer) { (Integer) -> void } -> :c | " \
             "(Symbol, Symbol) { (Integer) -> void } -> :d"
    expect(answers(OverloadReachCap.walked(closed, [wide, wide])).last).to be_nil
    by_first = "(Integer, untyped) { (Integer) -> void } -> :a | (Symbol, Object) { (Integer) -> void } -> :b"
    expect(answers(OverloadReachCap.walked(by_first, [wide, wide]))).to eq([%w[:a :b], ":a | :b", ["Integer"]])
  end

  it "keeps every arm P3 would pick from one of the lists" do
    overloads = "(Float, Integer) { (Integer) -> void } -> :f | (Integer, Symbol) { (Integer) -> void } -> :i"
    expect(widened(overloads, [integer], 7, others: [c.bot]).last.first).to eq(%w[:f :i])
    expect(widened(overloads, [integer], 8, others: [c.bot]).last.first).to eq(%w[:f :i])
  end

  it "drops nothing from a list whose arguments are all two-member unions" do
    pairs = [c.union(integer, c.nominal_of("Symbol"))] * 4
    i = (["Integer"] * 4).join(", ")
    y = (["Symbol"] * 4).join(", ")
    expect(lists.of(pairs).size).to eq(1)
    p1 = "(nil, #{i}) -> :a | (Object, #{y}) -> :b | (Object, #{i}) -> :c"
    expect(answers(OverloadReachCap.walked(p1, [c.untyped, *pairs])).first).to eq(%w[:a :b :c])
    p3 = "(Float, #{i}) -> :f | (Integer, #{i}) -> :i | (Integer, #{y}) -> :y"
    expect(answers(OverloadReachCap.walked(p3, [c.bot, *pairs])).first).to eq(%w[:f :i :y])
  end

  it "never answers less than the lists it stands for" do
    calls = OverloadReachCap.calls(3000)
    stub_const("#{lists.name}::CAP", Float::INFINITY)
    split = calls.filter_map do |declaration, args|
      [declaration, args, OverloadReachCap.walked(declaration, args)] if lists.of(args).size.between?(9, 200)
    end
    stub_const("#{lists.name}::CAP", 8)
    wrong = split.filter_map do |declaration, args, reached|
      found = OverloadReachCap.narrowed(reached, OverloadReachCap.walked(declaration, args))
      "#{declaration} at (#{args.map(&:describe).join(', ')}) #{found.join(', ')}" unless found.empty?
    end
    expect(split.size).to be > 1000
    expect(wrong).to eq([])
  end
end
