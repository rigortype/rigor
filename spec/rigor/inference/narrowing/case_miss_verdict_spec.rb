# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Inference::Narrowing::CaseMissVerdict do
  let(:scope) { Rigor::Scope.empty }

  def parse(source)
    Prism.parse(source).value.statements.body.first
  end

  def indexed_scope(source, rbs: nil)
    if rbs
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "test.rbs"), rbs)
        env = Rigor::Environment.for_project(signature_paths: [dir])
        return index_with(source, env)
      end
    end

    index_with(source, Rigor::Environment.default)
  end

  def index_with(source, env)
    base = Rigor::Scope.empty(environment: env)
    ast = Prism.parse(source).value
    Rigor::Inference::ScopeIndexer.index(ast, default_scope: base).values.first
  end

  describe ".condition" do
    {
      "nil" => [nil, :matches],
      "true" => [nil, :no_match],
      "false" => [nil, :no_match],
      "0" => [nil, :no_match],
      "-1" => [nil, :no_match],
      "1.5" => [nil, :no_match],
      '"a"' => [nil, :no_match],
      "\"a\#{x}\"" => [nil, :no_match],
      ":foo" => [nil, :no_match],
      ":\"foo\#{x}\"" => [nil, :no_match],
      "/re/" => [nil, :no_match],
      "/re\#{x}/" => [nil, :no_match],
      "[1, 2]" => [nil, :no_match],
      "{ a: 1 }" => [nil, :no_match],
      "(1..3)" => [nil, :no_match],
      "(1..)" => [nil, :no_match],
      "(..3)" => [nil, :no_match],
      '("a".."z")' => [nil, :no_match],
      "(nil..nil)" => [nil, :unknown],
      "(..nil)" => [nil, :unknown],
      "(a..b)" => [nil, :unknown],
      "String" => [nil, :no_match],
      "Integer" => [nil, :no_match],
      "Object" => [nil, :matches],
      "Kernel" => [nil, :matches],
      "BasicObject" => [nil, :matches],
      "NilClass" => [nil, :matches],
      "TrueClass" => [true, :matches],
      "FalseClass" => [false, :matches],
      "Enumerable" => [nil, :unknown],
      "k" => [nil, :unknown],
      "*k" => [nil, :unknown],
      '"a".freeze' => [nil, :unknown],
      "->(x) { x.nil? }" => [nil, :unknown],
      "UNKNOWN_CONST" => [nil, :unknown]
    }.each do |source, (miss, expected)|
      it "answers #{expected.inspect} for `#{source}` against #{miss.inspect}" do
        expect(described_class.condition(parse(source), miss, scope)).to eq(expected)
      end
    end

    # Every Ruby-reopened class below is declared in RBS without `def self.===`, so `class_pattern_certainty` answers
    # `:no` and only `custom_case_equality?` can turn each one into `:unknown`.
    describe "custom self.=== spellings" do
      let(:custom_source) do
        <<~RUBY
          class Blank; def self.===(x) = x.nil?; end
          class SubBlank < Blank; end
          class ExtBlank; end
          def ExtBlank.===(x) = x.nil?
          module EqMod; def ===(x) = x.nil?; end
          class ExtendedBlank; extend EqMod; end
          class RbsParent; def self.===(x) = x.nil?; end
          module RbsBase; def ===(x) = x.nil?; end
          class RbsAM; def self.match_nil?(x) = x.nil?; singleton_class.alias_method(:===, :match_nil?); end
          SET = [nil]
          BLANK = ->(x) { x.nil? }
        RUBY
      end

      let(:custom_rbs) do
        <<~RBS
          class Blank
          end
          class SubBlank < Blank
          end
          class ExtBlank
          end
          class ExtendedBlank
          end
          class RbsParent
          end
          class RbsChild < RbsParent
          end
          module RbsBase
          end
          module RbsMid
            include RbsBase
          end
          class RbsExt
            extend RbsMid
          end
          class RbsAM
          end
          class RbsSdm
          end
          class RbsBlank
            def self.===: (untyped) -> bool
          end
          class PlainRbs
          end
        RBS
      end

      it "answers :unknown for every custom self.=== spelling in source, RBS ancestors, or RBS" do
        project = indexed_scope(custom_source, rbs: custom_rbs)

        %w[Blank SubBlank ExtBlank ExtendedBlank RbsChild RbsExt RbsAM RbsBlank SET BLANK].each do |name|
          expect(described_class.condition(parse(name), nil, project)).to eq(:unknown), name
        end
        expect(described_class.condition(parse("PlainRbs"), nil, project)).to eq(:no_match)
      end

      it "answers :unknown for cross-file singleton_class.define_method(:===) without poisoning PlainRbs" do
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "test.rbs"), custom_rbs)
          other = File.join(dir, "other.rb")
          File.write(other, "RbsSdm.singleton_class.define_method(:===) { |x| x.nil? }\n")
          env = Rigor::Environment.for_project(signature_paths: [dir])
          disc = Rigor::Inference::ScopeIndexer.discovered_def_index_for_paths([other])
          discovery = Rigor::Scope::DiscoveryIndex::EMPTY.with(
            discovered_parameter_envelopes: disc[:parameter_envelopes],
            contested_discovered_parameter_envelopes: {}
          )
          project = Rigor::Scope.empty(environment: env).with_discovery(discovery)

          expect(described_class.condition(parse("RbsSdm"), nil, project)).to eq(:unknown)
          expect(described_class.condition(parse("PlainRbs"), nil, project)).to eq(:no_match)
        end
      end
    end
  end

  describe ".clause" do
    it "combines per-condition verdicts with three-valued disjunction" do
      expect(described_class.clause([parse("nil"), parse('""')], nil, scope)).to eq(:matches)
      expect(described_class.clause([parse("->(x) { x.nil? }"), parse("nil")], nil, scope)).to eq(:matches)
      expect(described_class.clause([parse("0"), parse("1")], nil, scope)).to eq(:no_match)
      expect(described_class.clause([parse("String"), parse("k")], nil, scope)).to eq(:unknown)
      expect(described_class.clause([parse("->(x) { x.nil? }")], nil, scope)).to eq(:unknown)
    end
  end
end
