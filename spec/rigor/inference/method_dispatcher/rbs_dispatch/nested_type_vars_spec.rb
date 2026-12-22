# frozen_string_literal: true

require "spec_helper"

# Issue #1795 — what one argument says of a variable nested in a parameter's type, for the shapes
# spec/integration/fixtures/nested_method_type_var/ does not spell.
RSpec.describe Rigor::Inference::MethodDispatcher::RbsDispatch::NestedTypeVars do
  let(:comb) { Rigor::Type::Combinator }
  let(:integer) { comb.nominal_of("Integer") }
  let(:string) { comb.nominal_of("String") }
  let(:environment) do
    rbs = <<~RBS
      interface _NestedOne[T]
        def one: () -> T
      end
      class NestedTwice
        include Enumerable[Integer]
        include Enumerable[String]
      end
    RBS
    Rigor::Environment.new(rbs_loader: Rigor::Environment::RbsLoader.new(virtual_rbs: [["(spec: issue #1795)", rbs]]))
  end

  def array_of(*args) = comb.nominal_of("Array", type_args: args)

  def read(type, arg, names = %i[T U])
    parsed = RBS::Parser.parse_type(type, variables: names)
    described_class.read(parsed, arg, names, environment).transform_values { |readings| readings.map(&:type) }
  end

  it "reads the element an `Array` states" do
    expect(read("::Array[T]", array_of(integer))).to eq(T: [integer])
  end

  it "reads through a refinement of an Array" do
    expect(read("::Array[T]", comb.non_empty_array(integer))).to eq(T: [integer])
  end

  it "takes neither `bot` nor `top` nor `Dynamic[top]` for an element" do
    elements = [comb.bot, comb.top, comb.untyped]
    expect(elements.map { |element| read("::Array[T]", array_of(element)) }).to all(be_empty)
  end

  it "reads a closed Hash shape and no open one" do
    closed = comb.hash_shape_of({ a: integer })
    open = comb.hash_shape_of({ a: integer }, extra_keys: :open)
    expect(read("::Hash[T, U]", closed)).to eq(T: [comb.nominal_of("Symbol")], U: [integer])
    expect(read("::Hash[T, U]", open)).to be_empty
  end

  it "declines a union whose interface arm names another variable" do
    expect(read("::Array[T] | ::_NestedOne[T]", array_of(integer))).to eq(T: [integer])
    expect(read("::Array[T] | ::_NestedOne[U]", array_of(integer))).to be_empty
  end

  it "declines an ancestor reached with two argument lists" do
    expect(read("::Enumerable[T]", array_of(integer))).to eq(T: [integer])
    expect(read("::Enumerable[T]", comb.nominal_of("NestedTwice"))).to be_empty
  end

  it "declines an application whose arity is not the class's" do
    expect(read("::Hash[T]", comb.nominal_of("Hash", type_args: [integer]))).to be_empty
  end

  it "declines a tuple of another size" do
    expect(read("[T, U]", comb.tuple_of(integer, string))).to eq(T: [integer], U: [string])
    expect(read("[T, U]", comb.tuple_of(integer))).to be_empty
    expect(read("[T, U]", comb.tuple_of(integer, string, integer))).to be_empty
  end

  it "stops at the depth limit" do
    nest = lambda do |depth|
      ["#{'::Array[' * depth}T#{']' * depth}", depth.times.inject(integer) { |type, _| array_of(type) }]
    end
    expect(read(*nest.call(8))).to eq(T: [integer])
    expect(read(*nest.call(9))).to be_empty
  end

  it "erases a collection inside a literal, and keeps a declared element's tuple" do
    pair = comb.tuple_of(integer, string)
    expect(read("::Array[T]", comb.tuple_of(comb.tuple_of))).to eq(T: [array_of(comb.untyped)])
    expect(read("::Array[T]", comb.tuple_of(pair))).to eq(T: [array_of(comb.union(integer, string, comb.untyped))])
    expect(read("::Array[T]", array_of(pair))).to eq(T: [pair])
  end
end
