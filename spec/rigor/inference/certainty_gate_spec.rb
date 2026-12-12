# frozen_string_literal: true

require "spec_helper"
require "rigor/source/node_children"

# Issue #3773 S3 — the one certainty gate (docs/internal-spec/inference-engine.md § "One certainty gate"). What each
# reader concludes through it is pinned in spec/integration/optimistic_doubt_matrix_spec.rb.
RSpec.describe Rigor::Inference::CertaintyGate do
  origin = Rigor::Inference::OptimisticOrigin

  let(:type) { Rigor::Type::Combinator.nominal_of("String") }
  let(:node) { Prism.parse("v", scopes: [[:v]]).value.statements.body.first }
  let(:scope) { Rigor::Scope.empty.with_local(:v, type) }

  def marked(cause) = cause ? scope.with_optimistic_local(:v, cause, miss: nil) : scope

  {
    nil => %i[truthy truthy],
    origin::IMPLICITLY_RETURNS_NIL => [nil, nil],
    origin::PLUGIN_NIL_FREE => [nil, nil],
    origin::COPIED => [nil, nil],
    origin::DERIVED => [:truthy, nil]
  }.each do |cause, (carrier, any_doubt)|
    it "over #{cause.inspect} answers a typing reader #{carrier.inspect} and a reporting one #{any_doubt.inspect}" do
      expect(described_class.truthiness(node, type, marked(cause), declines_on: :carrier)).to eq(carrier)
      expect(described_class.truthiness(node, type, marked(cause), declines_on: :any_doubt)).to eq(any_doubt)
      expect(described_class.doubtful?(node, marked(cause), declines_on: :carrier)).to be(carrier.nil?)
      expect(described_class.doubtful?(node, marked(cause), declines_on: :any_doubt)).to be(any_doubt.nil?)
    end
  end

  it "answers what the type proves, and nil where it proves nothing" do
    combinator = Rigor::Type::Combinator
    { combinator.constant_of(nil) => :falsey, combinator.constant_of(1) => :truthy,
      combinator.union(combinator.constant_of(nil), type) => nil, combinator.bot => nil }.each do |read, expected|
      expect(described_class.truthiness(node, read, scope, declines_on: :carrier)).to eq(expected)
    end
  end

  it "takes the reader's doubt with no default, and no other value" do
    expect { described_class.doubtful?(node, scope) }.to raise_error(ArgumentError, /declines_on/)
    expect { described_class.doubtful?(node, scope, declines_on: :nothing) }.to raise_error(ArgumentError, /:nothing/)
  end

  # The ratchet: a reader that asks the raw judgment, or the resolver, itself can forget the mark. The resolver's one
  # other caller is the write sites' reader, which binds the cause and judges nothing.
  describe "as the only reader of the raw judgment" do
    def breaches(path, source)
      found = []
      walk = lambda do |node, owner|
        owner = node.name if node.is_a?(Prism::DefNode)
        found << [path, owner, node.name] if node.is_a?(Prism::CallNode) && raw?(node)
        node.rigor_each_child { |child| walk.call(child, owner) }
      end
      walk.call(Prism.parse(source).value, nil)
      found
    end

    # `Narrowing.predicate_certainty(type)`, also receiverless inside `Narrowing`; `OptimisticOrigin.typing_cause` and
    # `.resolve`. `InferredParamGuard` has a two-argument method of the first name.
    def raw?(call)
      case call.name
      when :predicate_certainty then call.arguments&.arguments&.size == 1
      when :typing_cause then true
      when :resolve then call.receiver&.slice.to_s.end_with?("OptimisticOrigin")
      else false
      end
    end

    it "finds no other caller in lib" do
      root = File.expand_path("../../..", __dir__)
      found = Dir.glob("lib/**/*.rb", base: root).flat_map do |path|
        breaches(path, File.read(File.join(root, path), encoding: Encoding::UTF_8))
      end
      gate = "lib/rigor/inference/certainty_gate.rb"
      expect(found).to contain_exactly(
        [gate, :truthiness, :predicate_certainty], [gate, :doubtful?, :typing_cause], [gate, :doubtful?, :resolve],
        ["lib/rigor/inference/statement_evaluator.rb", :optimistic_origin_for, :resolve]
      )
    end

    it "sees each spelling a reader could use" do
      source = <<~RUBY
        def a(type) = predicate_certainty(type)
        def b(type) = Inference::Narrowing.predicate_certainty(type)
        def c(node) = OptimisticOrigin.typing_cause(node, scope).nil?
        def d(node) = Inference::OptimisticOrigin.resolve(node, scope).nil?
        def e(node) = predicate_certainty(node, scope)
      RUBY
      expect(breaches("x.rb", source).map { |_, owner, _| owner }).to eq(%i[a b c d])
    end
  end
end
