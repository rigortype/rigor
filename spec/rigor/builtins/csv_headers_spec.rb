# frozen_string_literal: true

require "spec_helper"

# Issue #4307 — what the headers answer is in an environment that cannot name the classes. The readings and the
# answers in a real environment are `spec/integration/csv_headers_return_spec.rb`.
RSpec.describe Rigor::Builtins::CsvHeaders do
  def environment(known:, params: [])
    loader = instance_double(Rigor::Environment::RbsLoader, class_type_param_names: params)
    instance_double(Rigor::Environment, rbs_loader: loader).tap do |double|
      allow(double).to receive(:class_known?) { |name| known.include?(name) }
    end
  end

  def headers_type(method_name, env) = described_class.headers_type(method_name, env)&.describe

  let(:both) { %w[CSV::Table CSV::Row] }

  it "gives CSV::Table the row as its argument when it declares one parameter" do
    expect(headers_type(:read, environment(known: both, params: [:Elem]))).to eq("CSV::Table[CSV::Row]")
  end

  it "gives CSV::Table no argument when it declares none" do
    expect(headers_type(:read, environment(known: both))).to eq("CSV::Table")
  end

  it "names nothing when CSV::Table declares more parameters than the row fills" do
    expect(headers_type(:read, environment(known: both, params: %i[A B]))).to be_nil
  end

  it "names nothing when either class is missing" do
    expect(headers_type(:read, environment(known: %w[CSV::Table]))).to be_nil
    expect(headers_type(:parse_line, environment(known: %w[CSV::Row]))).to be_nil
  end

  # Neither shape says what `headers:` holds at run time, so neither is `off` without it.
  it "does not read off from an open shape or one with an optional key" do
    string = Rigor::Type::Combinator.nominal_of("String")
    [{ extra_keys: :open }, { optional_keys: [:col_sep] }].each do |policy|
      shape = Rigor::Type::Combinator.hash_shape_of({ col_sep: string }, **policy)
      reading = described_class.read(args: [string, shape], call_node: nil, block_type: nil, method_name: :read)
      expect(reading).to eq(:unknown)
    end
  end

  it "answers Dynamic[top] for on and unknown where it names nothing" do
    off = Rigor::Type::Combinator.nominal_of("Array")
    written = Prism.parse('CSV.read("x", headers: true)').value.statements.body.first
    shape = Rigor::Type::Combinator.hash_shape_of(headers: Rigor::Type::Combinator.constant_of(true))
    answer = described_class.answer(
      off, args: [Rigor::Type::Combinator.nominal_of("String"), shape], call_node: written, block_type: nil,
           method_name: :read, environment: environment(known: [])
    )
    expect(answer).to eq(Rigor::Type::Combinator.untyped)
  end
end
