# frozen_string_literal: true

require "spec_helper"

# ADR-139 R2 (#3789) — the marks and fact sets of a raise edge, field by field. A mark or a fact a source does not hold
# must not reach the clause, whether or not a program moves it without its binding today.
RSpec.describe Rigor::Scope do # rubocop:disable RSpec/SpecFilePathFormat
  let(:string) { Rigor::Type::Combinator.nominal_of("String") }
  let(:empty) { described_class.empty(environment: Rigor::Environment.default) }
  let(:body) { Prism.parse("xs.each { |x| run }").value.statements }
  let(:bound) { empty.with_local(:x, string).with_local(:y, string).with_ivar(:@x, string) }

  # The clause's entry when the body of `entry` raises from `entry` and from `source`, entered in the body's own frame,
  # or in the block that declares `x`.
  def clause(entry, source, in_block: false)
    sources = Rigor::Inference::RaiseSources.collector(body, entry)
    in_block ? sources.record(body.body.first.block.body, source) : sources.push(source)
    entry.at_raise_edge(sources)
  end

  describe "a mark" do
    it "that intersects at a join is gone where a source lacks it" do
      marked = bound.with_local_declaration_mark(:x).with_construction_fact(:x, :synthesised)
      entered = clause(marked, bound)
      expect(entered.declaration_sourced).to be_empty
      expect(entered.construction_fact?(:x)).to be(false)
      expect(clause(marked, marked).construction_fact?(:x)).to be(true)
    end

    it "that unions at a join is there where only a source holds it" do
      expect(clause(bound, bound.with_optimistic_local(:x, :bet)).optimistic_locals).to have_key(:x)
    end

    it "of a name the source's block declares is the entry's" do
      marked = bound.with_local_declaration_mark(:x).with_construction_fact(:x, :synthesised)
      entered = clause(marked, bound.with_optimistic_local(:x, :bet).with_optimistic_local(:y, :bet), in_block: true)
      expect(entered.declaration_sourced).to eq(marked.declaration_sourced)
      expect(entered.construction_fact?(:x)).to be(true)
      expect(entered.optimistic_locals.keys).to eq([:y])
    end
  end

  describe "a fact set" do
    let(:fact) do
      Rigor::Analysis::FactStore::Fact.new(
        bucket: :relational, target: Rigor::Analysis::FactStore::Target.local(:x), predicate: :<, payload: 1
      )
    end
    let(:entry) do
      bound.with_fact(fact).with_bot_guard_classes(:local, :x, ["Integer"]).with_struct_fold_safe(Set[:x].freeze)
    end

    it "keeps what every source holds" do
      entered = clause(entry, entry.with_local(:z, string))
      expect(entered.fact_store.facts).to eq([fact])
      expect(entered.bot_guard_classes_for(:local, :x)).to eq(["Integer"])
      expect(entered.struct_fold_safe_locals).to eq(Set[:x])
    end

    it "drops what a source does not hold" do
      entered = clause(entry, bound)
      expect(entered.fact_store.facts).to eq([])
      expect(entered.bot_guard_classes_for(:local, :x)).to be_nil
      expect(entered.struct_fold_safe_locals).to be_empty
    end
  end

  # A record left behind would join the pre-guard type back into the withheld binding at the next call that may rebind
  # the variable (`#forget_guard_narrowings`).
  describe "an instance variable a class guard narrowed before the body moved it" do
    it "keeps no guard record" do
      guarded = bound.with_guarded_ivar(:@x, string, Rigor::Type::Combinator.constant_of(nil))
      entered = clause(guarded, guarded.with_ivar(:@x, Rigor::Type::Combinator.constant_of(3)))
      expect(entered.forget_guard_narrowings.ivar(:@x)).to eq(Rigor::Type::Combinator.untyped)
    end
  end

  describe "a name a source does not bind" do
    it "reads `Dynamic[top]`" do
      matched = bound.with_global(:$~, string)
      expect(clause(matched, matched.forget_match_globals).global(:$~)).to eq(Rigor::Type::Combinator.untyped)
    end
  end
end
