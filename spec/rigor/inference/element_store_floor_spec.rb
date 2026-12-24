# frozen_string_literal: true

require "spec_helper"

# Issue #2426 — each store form, and the shapes the class-ivar census spec cannot seed an ivar with.
RSpec.describe Rigor::Inference::ElementStoreFloor do
  let(:comb) { Rigor::Type::Combinator }
  let(:string) { comb.nominal_of("String") }
  let(:strings) { comb.nominal_of("Array", type_args: [string]) }
  let(:set) { comb.nominal_of("Set", type_args: [string]) }

  # The type `seed` widens to after each of `calls`, written on a receiver `@a`.
  def widen(seed, *calls)
    observed = described_class::Observed.new
    calls.each do |source|
      node = Prism.parse("@a#{source}").value.statements.body.first
      observed.record(node.is_a?(Prism::CallNode) ? node.name : :[]=, node)
    end
    described_class.widen(seed, observed).describe(:short)
  end

  def arrays_of(element) = comb.nominal_of("Array", type_args: [element])

  def listed(*values) = arrays_of(comb.union(*values.map { |v| comb.constant_of(v) }))

  it "floors the element on a literal it does not admit, wherever the call puts it" do
    [" << 1", ".push('a', 1)", ".append(1)", ".unshift(1)", ".prepend(1)", ".insert(0, 'a', 1)", ".fill(1)",
     ".fill(1, 2)", "[0] = 1", "[x] = 1", "[0, 1] = 1", "[0..1] = 1", "[0] ||= 1", "[0] &&= 1", ".concat(['a', 1])",
     ".replace([1])", " << 1.5", " << :a", " << :\"a\#{x}\"", " << true", " << false", " << nil"].each do |call|
      expect(widen(strings, call)).to eq("Array[Dynamic[top]]"), call
    end
  end

  it "floors the element on a store whose value is not known" do
    [" << x", ".push(*x)", ".insert(0, *x)", ".insert(*x)", ".push(a: 1)", ".concat(x)", ".concat(['b'], x)",
     ".concat([*x])", ".fill('b') { 1 }", ".map!(&:size)", ".collect!(&:size)", ".flatten!", ".replace(x)", "[0] = x",
     "[0] += 1"].each do |call|
      expect(widen(strings, call)).to eq("Array[Dynamic[top]]"), call
    end
    node = Prism.parse("def m(...) = @a.insert(...)").value.statements.body.first.body.body.first
    observed = described_class::Observed.new
    observed.record(:insert, node)
    expect(described_class.widen(strings, observed).describe(:short)).to eq("Array[Dynamic[top]]")
  end

  it "keeps an element that lists values beside the untyped one" do
    pair = comb.tuple_of(comb.union(comb.constant_of(:a), comb.constant_of(:b)), string)
    [listed(1, 2), listed(:a, :b), listed(true, false), arrays_of(comb.nominal_of("TrueClass")), arrays_of(pair),
     arrays_of(listed(1, 2)), arrays_of(comb.hash_shape_of(op: listed(:a, :b).type_args.first))].each do |seed|
      floored = arrays_of(comb.union(seed.type_args.first, comb.untyped))
      expect(widen(seed, " << x", " << 1.5")).to eq(floored.describe(:short))
    end
  end

  it "leaves an element that holds a part of a class" do
    [comb.non_empty_string, comb.union(comb.constant_of(0), comb.positive_int), arrays_of(comb.non_empty_string),
     comb.tuple_of(comb.constant_of(:a), comb.non_negative_int),
     comb.hash_shape_of(op: comb.constant_of(:a), size: comb.non_negative_int)].each do |element|
      seed = arrays_of(element)
      expect(widen(seed, " << x", " << 1.5")).to eq(seed.describe(:short))
    end
  end

  it "floors an element made of classes" do
    [comb.union(string, comb.constant_of(nil)), comb.tuple_of(string, string), strings].each do |element|
      expect(widen(arrays_of(element), " << 1")).to eq("Array[Dynamic[top]]"), element.describe(:short)
    end
    expect(widen(arrays_of(comb.union(string, comb.untyped)), " << x")).to eq("Array[Dynamic[top]]")
  end

  it "types each scalar literal" do
    objects = arrays_of(comb.nominal_of("Object"))
    [" << 1", " << 1.5", " << :a", " << 'a'", " << :\"a\#{x}\"", " << \"a\#{x}\"", " << true", " << false", " << nil",
     "[0] &&= 'b'"].each do |call|
      expect(widen(objects, call)).to eq("Array[Object]"), call
    end
    expect(widen(objects, " << x")).to eq("Array[Dynamic[top]]")
    expect(widen(objects, ' << :"\xFF"')).to eq("Array[Dynamic[top]]")
  end

  it "keeps the element where each call removes, reorders or stores a literal it admits" do
    [" << 'b'", ".push('a', \"\#{x}\")", ".insert(1, 'b')", ".fill('b', 1, 2)", ".concat(['b'])", "[0] = 'b'",
     "[0] ||= 'b'", ".sort!", ".delete(1)", ".pop", ".clear"].each do |call|
      expect(widen(strings, call)).to eq("Array[String]"), call
    end
    expect(widen(strings, " << 'b'", ".pop", " << 1")).to eq("Array[Dynamic[top]]")
  end

  it "reads a Set through its own adders alone" do
    [" << 1", ".add(1)", ".add?(1)", ".merge([1])", ".merge(x)", ".replace([1])", ".map!(&:size)"].each do |call|
      expect(widen(set, call)).to eq("Set[Dynamic[top]]"), call
    end
    [" << 'b'", ".merge(['b'])", ".delete(1)", ".subtract([1])", ".push(1)"].each do |call|
      expect(widen(set, call)).to eq("Set[String]"), call
    end
    expect(widen(strings, ".add(1)")).to eq("Array[String]")
  end

  it "keeps a non-empty witness only when no call can empty the array" do
    seed = comb.non_empty_array(string)
    expect(widen(seed, " << 1")).to eq("non-empty-array[Dynamic[top]]")
    expect(widen(seed, " << 1", ".merge(1)")).to eq("non-empty-array[Dynamic[top]]")
    expect(widen(seed, " << 1", ".pop")).to eq("Array[Dynamic[top]]")
  end

  it "leaves an Array without type arguments and a class of another name alone" do
    expect(widen(comb.nominal_of("Array"), " << 1")).to eq("Array")
    expect(widen(comb.nominal_of("Box", type_args: [string]), " << 1")).to eq("Box[String]")
  end
end
