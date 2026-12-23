# frozen_string_literal: true

require "spec_helper"

# Issue #2426 — each store form, and the shapes the class-ivar census spec cannot seed an ivar with.
RSpec.describe Rigor::Inference::StoredLiteralJoin do
  let(:comb) { Rigor::Type::Combinator }
  let(:string) { comb.nominal_of("String") }
  let(:strings) { comb.nominal_of("Array", type_args: [string]) }

  # The type `seed` widens to after each of `calls`, written on a receiver `@a`.
  def widen(seed, *calls)
    observed = described_class::Observed.new
    calls.each do |source|
      node = Prism.parse("@a#{source}").value.statements.body.first
      observed.record(node.is_a?(Prism::CallNode) ? node.name : :[]=, node)
    end
    described_class.widen(seed, observed).describe(:short)
  end

  def listed(*values) = comb.nominal_of("Array", type_args: [comb.union(*values.map { |v| comb.constant_of(v) })])

  it "joins a literal the element does not admit, wherever the call puts it" do
    [" << 1", ".push('a', 1)", ".append(1)", ".unshift(1)", ".prepend(1)", ".insert(0, 'a', 1)", ".fill(1)",
     ".fill(1, 2)", "[0] = 1", "[0] ||= 1", "[0] &&= 1", ".concat(['a', 1])", ".concat(x, [1])",
     ".replace([1])"].each do |call|
      expect(widen(strings, call)).to eq("Array[Integer | String]"), call
    end
  end

  it "joins into a Set through its own adders alone" do
    set = comb.nominal_of("Set", type_args: [string])
    [" << 1", ".add(1)", ".add?(1)", ".merge([1])", ".replace([1])"].each do |call|
      expect(widen(set, call)).to eq("Set[Integer | String]"), call
    end
    expect(widen(set, ".push(1)")).to eq("Set[String]")
    expect(widen(strings, ".add(1)")).to eq("Array[String]")
  end

  it "joins each kind of scalar literal" do
    expect(widen(strings, " << 1.5")).to eq("Array[Float | String]")
    expect(widen(strings, " << :a")).to eq("Array[:a | String]")
    expect(widen(strings, " << :\"a\#{x}\"")).to eq("Array[String | Symbol]")
    expect(widen(strings, " << true", " << false")).to eq("Array[bool | String]")
    expect(widen(listed(1, 2), " << 'a'")).to eq("Array[1 | 2 | String]")
    expect(widen(listed(1, 2), " << \"a\#{x}\"")).to eq("Array[1 | 2 | String]")
  end

  # A `case` may name the listed values one by one, so a class in their place would leave it inexhaustive.
  it "adds a value to an element that lists values of its class" do
    expect(widen(listed(1, 2), " << 3")).to eq("Array[1 | 2 | 3]")
    expect(widen(listed(:on, :off), " << :auto")).to eq("Array[:auto | :off | :on]")
  end

  it "keeps the element where the call stores what it admits, nil, or no literal" do
    [" << 'b'", ".push('a', \"\#{x}\")", ".concat(['b'])", ".sort!", ".delete(1)", " << nil", " << x", ".push(*x, 1)",
     ".insert(1, 'b')", ".fill('b', 1, 2)", ".fill(1) { 'b' }", "[x] = 1", "[0, 1] = 1", "[0..1] = 1", "[0] += 1",
     "[x] ||= 1", ".map!(&:size)", ".push(a: 1)"].each do |call|
      expect(widen(strings, call)).to eq("Array[String]"), call
    end
  end

  it "keeps a non-empty witness only when no call can empty the array" do
    seed = comb.non_empty_array(string)
    expect(widen(seed, " << 1")).to eq("non-empty-array[Integer | String]")
    expect(widen(seed, " << 1", ".merge(1)")).to eq("non-empty-array[Integer | String]")
    expect(widen(seed, " << 1", ".pop")).to eq("Array[Integer | String]")
  end

  it "leaves an Array without type arguments and a class of another name alone" do
    expect(widen(comb.nominal_of("Array"), " << 1")).to eq("Array")
    expect(widen(comb.nominal_of("Box", type_args: [string]), " << 1")).to eq("Box[String]")
  end
end
