# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/closure_timing_oracle"

# ADR-138 G3 (#3779 R1): a row of the non-escaping catalogue survives CRuby. Every (class, selector)
# `ClosureEscapeAnalyzer.classify` answers `:non_escaping` for is called under the interpreter
# (spec/support/closure_timing_oracle.rb), and a row whose block ran after the call returned, or stayed reachable
# from the result or the receiver, is refuted. #3752 (`Enumerator::Lazy#map`) and #1311 (`chunk_while`) were such rows.
RSpec.describe "the non-escaping catalogue against the interpreter (ADR-138 G3)" do
  def oracle = ClosureTimingOracle

  def label((name, side, selector)) = "#{name}#{side == :singleton ? '.' : '#'}#{selector}"

  def verdicts(samples: oracle::SAMPLES, rows: oracle.rows - oracle::NO_BLOCK.keys)
    rows.group_by { |row| oracle.verdict(oracle.observe(*row, samples: samples)) }
        .transform_values { |list| list.map { |row| label(row) }.sort }
  end

  let(:answers) { verdicts }

  it "has samples for every class of the catalogue, and for no other" do
    analyzer = Rigor::Inference::ClosureEscapeAnalyzer
    expect(oracle::SAMPLES.keys).to match_array(analyzer::NON_ESCAPING.keys + analyzer::MIXIN_NON_ESCAPING.keys)
  end

  # #3752: the Enumerator::Lazy entry reads ENUMERABLE_NON_ESCAPING whole, so the methods a lazy enumerator chains
  # are rows the interpreter refutes. The fix empties this.
  it "finds no row whose block ran after the call returned, or that kept it" do
    chaining = %w[collect collect_concat drop_while filter filter_map find_all flat_map map reject select take_while]
    expect(answers.slice(:deferred, :kept)).to eq({ deferred: chaining.map { |name| "Enumerator::Lazy##{name}" } })
  end

  # A row no sample ran proves nothing. The rows left uncalled take no block, and each is still a row.
  it "ran the block of every row inside the call, but the rows that take none" do
    expect(answers.slice(:never_ran, :uncallable)).to eq({})
    expect(oracle::NO_BLOCK.keys - oracle.rows).to eq([])
    owners = oracle::NO_BLOCK.keys.map { |name, _, selector| Object.const_get(name).method(selector).owner }
    expect(owners.uniq).to eq([IO.singleton_class])
  end

  it "reads every selector the catalogue lists for a class its samples answer" do
    analyzer = Rigor::Inference::ClosureEscapeAnalyzer
    listed = analyzer::NON_ESCAPING.flat_map { |name, list| list.map { |selector| [name, selector] } }
    read = oracle.rows.map { |name, _, selector| [name, selector] }
    expect((listed - read).map { |name, selector| "#{name}##{selector}" }.sort).to eq([])
    expect(oracle.rows).to include(["Array", :instance, :each], ["IO", :singleton, :foreach],
                                   ["Enumerable", :instance, :map], ["Hash", :instance, :tap])
  end

  # A value typed as a class may be an instance of a core subclass. `Enumerator::Lazy` is an `Enumerator`, and a
  # blockless `each_slice` on a lazy enumerator is typed `Enumerator` (#3800): these are the selectors the
  # `Enumerator` rows get wrong for it.
  it "pins the rows a core subclass instance refutes" do
    rows = oracle.rows.select { |name, side, _| side == :instance && oracle::SUBCLASS_SAMPLES.key?(name) }
    refuted = verdicts(samples: oracle::SUBCLASS_SAMPLES, rows: rows).slice(:deferred, :kept).values.flatten.sort
    expect(refuted).to eq(%w[collect collect_concat drop_while filter filter_map find_all flat_map map reject select
                             take_while].map { |selector| "Enumerator##{selector}" })
  end

  # The oracle against rows written by hand: one that defers, and one that runs in the call.
  describe "a verdict" do
    it "refutes a block run only once the result is forced, and passes one run in the call" do
      lazy = oracle.observe("Enumerator::Lazy", :instance, :map)
      eager = oracle.observe("Array", :instance, :map)
      expect([oracle.verdict(lazy), oracle.verdict(eager)]).to eq(%i[deferred immediate])
      expect(lazy.witness).to match(/ran 0 time\(s\) in the call and \d+ once its result was drained/)
    end

    it "refutes a block the result keeps, forced or not" do
      expect(oracle.verdict(oracle.observe("Array", :instance, :chunk_while))).to eq(:deferred)
      expect(oracle.verdict(oracle.observe("Enumerator", :instance, :with_index))).to eq(:immediate)
    end
  end
end
