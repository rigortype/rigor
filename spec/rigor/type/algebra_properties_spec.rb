# frozen_string_literal: true

require "spec_helper"

# Issue #3512 — property specs over the type algebra. Each law is one the type specification binds, quoted
# beside it, and each runs over `TypePropertyGenerator::CASES` seeded draws (`spec/support/type_property_generator.rb`;
# replay a failure with the `RIGOR_PROPERTY_SEED` its message prints). Subtyping laws run on static draws only:
# relations-and-certainty.md says gradual consistency, which `accepts` applies to `Dynamic`, is not transitive.
RSpec.describe "Rigor type algebra properties" do
  include TypePropertyGenerator

  let(:combinator) { Rigor::Type::Combinator }

  describe "union normalisation (normalization.md)" do
    # § "Determinism": equivalent inputs produce identical outputs, so operand order cannot matter.
    it "is commutative" do
      for_all_types(2) { |a, b| expect(combinator.union(a, b)).to eq(combinator.union(b, a)) }
    end

    # § "Rules": flatten nested unions.
    it "is associative" do
      for_all_types(3) do |a, b, c|
        expect(combinator.union(combinator.union(a, b), c)).to eq(combinator.union(a, combinator.union(b, c)))
      end
    end

    # § "Rules": remove duplicate union operands.
    it "is idempotent" do
      for_all_types(1) { |a| expect(combinator.union(a, a)).to eq(a) }
    end

    # value-lattice.md: `T | bot = T`.
    it "has bot as its identity" do
      for_all_types(1) { |a| expect(combinator.union(a, combinator.bot)).to eq(a) }
    end

    # value-lattice.md: `T | top = top`.
    it "has top as its absorbing element" do
      for_all_types(1) { |a| expect(combinator.union(a, combinator.top)).to eq(combinator.top) }
    end

    # § "Determinism": a normalised union fed back through normalisation is unchanged.
    it "is idempotent as a normalisation" do
      for_all_types(2) do |a, b|
        joined = combinator.union(a, b)
        members = joined.is_a?(Rigor::Type::Union) ? joined.members : [joined]
        expect(combinator.union(*members)).to eq(joined)
      end
    end

    # § "Member absorption": absorption never changes which values the union admits, so the join still
    # accepts each operand (a `Dynamic` operand is accepted through its own arm).
    it "accepts each of its operands" do
      for_all_types(2) do |a, b|
        joined = combinator.union(a, b)
        expect([joined.accepts(a).trinary, joined.accepts(b).trinary]).to all(eq(Rigor::Trinary.yes))
      end
    end
  end

  describe "intersection normalisation (normalization.md, value-lattice.md)" do
    it "has top as its identity" do
      for_all_types(1) { |a| expect(combinator.intersection(a, combinator.top)).to eq(a) }
    end

    it "has bot as its absorbing element" do
      for_all_types(1) { |a| expect(combinator.intersection(a, combinator.bot)).to eq(combinator.bot) }
    end

    it "is commutative" do
      for_all_types(2) do |a, b|
        expect(combinator.intersection(a, b)).to eq(combinator.intersection(b, a))
      end
    end
  end

  describe "subtyping on static types (relations-and-certainty.md)" do
    it "is reflexive" do
      for_all_types(1, gradual: false) { |a| expect(a.accepts(a).trinary).to eq(Rigor::Trinary.yes) }
    end

    it "has top above and bot below every type" do
      for_all_types(1, gradual: false) do |a|
        expect([combinator.top.accepts(a).trinary, a.accepts(combinator.bot).trinary])
          .to all(eq(Rigor::Trinary.yes))
      end
    end

    # Random triples are rarely a chain, so this walks every chain in a pool of draws instead: each pair the
    # pool proves (`yes`) is composed with every pair it proves from the middle type.
    it "is transitive" do
      pool = []
      for_all_types(1, gradual: false) { |a| pool << a }
      pool.uniq!
      proven = pool.to_h { |wider| [wider, pool.select { |narrower| wider.accepts(narrower).yes? }] }
      chains = 0
      pool.each do |top_type|
        proven[top_type].each do |middle|
          proven[middle].each do |bottom|
            next if bottom == middle || middle == top_type

            chains += 1
            expect(top_type.accepts(bottom).trinary).to eq(Rigor::Trinary.yes),
                                                        "#{top_type.describe(:short)} accepts " \
                                                        "#{middle.describe(:short)} accepts " \
                                                        "#{bottom.describe(:short)}, " \
                                                        "RIGOR_PROPERTY_SEED=#{TypePropertyGenerator.seed}"
          end
        end
      end
      expect(chains).to be_positive
    end
  end

  # internal-type-api.md § "Identity and Immutability": frozen, structural equality, and `==` / `eql?` /
  # `hash` in agreement. Two generators on one seed build each type twice, as distinct objects.
  describe "identity" do
    it "builds frozen types whose equal copies agree on ==, eql? and hash" do
      twin = TypePropertyGenerator::Gen.new(Random.new(TypePropertyGenerator.seed))
      for_all_types(1) do |a|
        b = twin.type
        expect([a.frozen?, a == b, a.eql?(b), a.hash == b.hash]).to eq([true, true, true, true])
      end
    end
  end
end
