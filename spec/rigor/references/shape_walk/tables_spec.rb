# frozen_string_literal: true

require "rigor/references/occurrence_scan"

# The mutant-arm samples: arm key => [a program that needs the arm, the name to scan it for]. A module keeps them out
# of the example group, so they can drive example generation.
module ReferencesArmSamples
  SAMPLES = {
    Prism::CallNode => ["label\n", :label], Prism::CallAndWriteNode => ["a.label &&= 1\n", :label],
    Prism::CallOrWriteNode => ["a.label ||= 1\n", :label], Prism::CallOperatorWriteNode => ["a.label += 1\n", :label],
    Prism::CallTargetNode => ["a.label, b = 1, 2\n", :label], Prism::DefNode => ["def label = 1\n", :label],
    Prism::StringNode => ["'label'\n", :label], Prism::SymbolNode => [":label\n", :label],
    Prism::ImplicitNode => ["{ label: }\n", :label], Prism::RegularExpressionNode => ["/label/\n", :label],
    Prism::MatchLastLineNode => ["1 if /label/\n", :label], Prism::XStringNode => ["`label`\n", :label],
    Prism::LocalVariableReadNode => ["label = 1\nlabel\n", :label],
    Prism::LocalVariableWriteNode => ["label = 1\n", :label],
    Prism::LocalVariableTargetNode => ["label, b = 1, 2\n", :label],
    Prism::LocalVariableAndWriteNode => ["label = 1\nlabel &&= 2\n", :label],
    Prism::LocalVariableOrWriteNode => ["label = 1\nlabel ||= 2\n", :label],
    Prism::LocalVariableOperatorWriteNode => ["label = 1\nlabel += 2\n", :label],
    Prism::ItLocalVariableReadNode => ["[1].each { it }\n", :it],
    Prism::RequiredParameterNode => ["def m(label) = 1\n", :label],
    Prism::OptionalParameterNode => ["def m(label = 1) = 1\n", :label],
    Prism::RequiredKeywordParameterNode => ["def m(label:) = 1\n", :label],
    Prism::OptionalKeywordParameterNode => ["def m(label: 1) = 1\n", :label],
    Prism::RestParameterNode => ["def m(*label) = 1\n", :label],
    Prism::KeywordRestParameterNode => ["def m(**label) = 1\n", :label],
    Prism::BlockParameterNode => ["def m(&label) = 1\n", :label],
    Prism::BlockLocalVariableNode => ["f { |a; label| }\n", :label],
    Prism::NilNode => ["nil\n", :nil?], Prism::TrueNode => %W[true\n true],
    Prism::FalseNode => %W[false\n false],
    Prism::SelfNode => ["self\n", :self], Prism::SourceFileNode => ["__FILE__\n", :__FILE__],
    Prism::SourceLineNode => ["__LINE__\n", :__LINE__],
    Prism::SourceEncodingNode => ["__ENCODING__\n", :__ENCODING__],
    Prism::RedoNode => ["while x do redo end\n", :redo],
    Prism::RetryNode => ["begin\nrescue\n  retry\nend\n", :retry],
    comment: ["# label\n", :label], data: ["__END__\nlabel\n", :label],
    Prism::ConstantPathNode => ["A::Label\n", :Label], Prism::ConstantPathTargetNode => ["A::Label, b = 1, 2\n", :Label]
  }.merge(
    { "InstanceVariable" => "@label", "ClassVariable" => "@@label", "GlobalVariable" => "$label",
      "Constant" => "Label" }.flat_map do |prefix, spelled|
      name = prefix == "Constant" ? :Label : :label
      { "Read" => "", "Write" => " = 1", "Target" => ", b = 1, 2", "AndWrite" => " &&= 1", "OrWrite" => " ||= 1",
        "OperatorWrite" => " += 1" }.map do |kind, rest|
        [Prism.const_get(:"#{prefix}#{kind}Node"), ["#{spelled}#{rest}\n", name]]
      end
    end.to_h
  ).freeze
  SUPER_ARMS = [Prism::SuperNode, Prism::ForwardingSuperNode].freeze
end

# Issue #3566 (ADR-136 WD6) — the walk's tables are closed over Prism's node kinds, and a missing arm refuses.
RSpec.describe Rigor::References::ShapeWalk::Tables do
  let(:node_kinds) do
    Prism.constants.map { |name| Prism.const_get(name) }.select { |kind| kind.is_a?(Class) && kind < Prism::Node }
  end

  let(:constant_fields) do
    [Prism::Reflection::ConstantField, Prism::Reflection::OptionalConstantField, Prism::Reflection::ConstantListField]
  end

  def fields(kind) = Prism::Reflection.fields_for(kind)

  def decided?(kind) = described_class::ARMS.key?(kind) || described_class::IRRELEVANT.key?(kind)

  # A kind needs a decision when it carries a name (a constant field), holds a name's or a literal's bytes (a
  # content location), or has no child or location field at all, so that its location is its own token.
  def name_bearing?(kind)
    fields(kind).any? do |field|
      constant_fields.include?(field.class) || described_class::CONTENT_LOCATIONS.include?(field.name)
    end || fields(kind).none? { |field| field.class.name.match?(/Node|Location/) }
  end

  it "reads the Prism it was written against, so the closure below is not vacuous" do
    expect(node_kinds.size).to be >= 151
    expect(node_kinds.count { |kind| name_bearing?(kind) }).to be >= 70
  end

  it "decides every node kind with a name-bearing field: an arm, or declared irrelevant" do
    undecided = node_kinds.select { |kind| name_bearing?(kind) && !decided?(kind) }

    expect(undecided).to be_empty, "add an arm to ARMS or a reason to IRRELEVANT for: #{undecided.join(', ')}"
  end

  it "decides every node kind with a `depth` or `locals` field (the twin for locals)" do
    undecided = node_kinds.select do |kind|
      fields(kind).any? { |field| %i[depth locals].include?(field.name) } && !decided?(kind)
    end

    expect(undecided).to be_empty
  end

  it "neither arms nor declares irrelevant a kind twice" do
    expect(described_class::ARMS.keys & described_class::IRRELEVANT.keys).to be_empty
  end

  it "partitions every node kind into the name-implicit table and the declared-explicit list" do
    implicit = described_class::NAME_IMPLICIT.keys
    explicit = described_class::NO_IMPLICIT_CALL

    expect([(implicit & explicit), (node_kinds - implicit - explicit), (implicit + explicit - node_kinds)])
      .to eq([[], [], []])
  end

  it "implies the enclosing def's name for `super` and zsuper, and fixed names everywhere else" do
    supers = described_class::NAME_IMPLICIT.select { |_, names| names.include?(:enclosing_def) }.keys

    expect(supers).to contain_exactly(Prism::SuperNode, Prism::ForwardingSuperNode)
    expect(described_class::NAME_IMPLICIT.values.flatten).to all(be_a(Symbol))
  end

  it "gives every arm a method the walk defines" do
    missing = described_class::ARMS.values.uniq.reject do |arm|
      Rigor::References::ShapeWalk.private_method_defined?(arm)
    end

    expect(missing).to be_empty
  end

  # The mutant-arm spec: with any one arm removed, a match that arm classified is no longer covered by exactly one
  # claim, so {OccurrenceScan} makes it a `mention.unclassified` row. A missing arm refuses rather than misses.
  describe "with one arm removed" do
    def covered(source, name, arms)
      stem = Rigor::References::BoundaryScan.stem(name)
      claims = Rigor::References::ShapeWalk.new(source, name: name, stem: stem, arms: arms).claims
      Rigor::References::BoundaryScan.matches(source, stem).count do |from, to|
        claims.one? { |claim| claim.range.begin <= from && claim.range.end >= to }
      end
    end

    it "has a sample for every arm but the `super` arms, which claim no match" do
      expect(described_class::ARMS.keys - ReferencesArmSamples::SAMPLES.keys).to match_array(ReferencesArmSamples::SUPER_ARMS)
    end

    ReferencesArmSamples::SAMPLES.each do |key, (source, name)|
      it "covers every match of #{key} with the arm, and not every one without it" do
        all = Rigor::References::BoundaryScan.matches(source, Rigor::References::BoundaryScan.stem(name)).size

        expect([covered(source, name, described_class::ARMS), all]).to eq([all, all])
        expect(covered(source, name, described_class::ARMS.except(key))).to be < all
      end
    end

    ReferencesArmSamples::SUPER_ARMS.each do |key|
      it "emits no `super` row without the #{key} arm" do
        source = key == Prism::SuperNode ? "def label = super()\n" : "def label = super\n"
        rows = lambda do |arms|
          Rigor::References::ShapeWalk.new(source, name: :label, stem: "label", arms: arms).super_claims.size
        end

        expect([rows.call(described_class::ARMS), rows.call(described_class::ARMS.except(key))]).to eq([1, 0])
      end
    end
  end
end
