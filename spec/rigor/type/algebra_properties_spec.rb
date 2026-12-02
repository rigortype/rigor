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

    # § "Rules": remove duplicate union operands. The duplicate is an equal copy, not the same object, which
    # `union` returns unchanged before normalising.
    it "is idempotent" do
      for_all_types(1, twin: true) { |a, copy| expect(combinator.union(a, copy)).to eq(a) }
    end

    # value-lattice.md: `T | bot = T`.
    it "has bot as its identity" do
      for_all_types(1) { |a| expect(combinator.union(a, combinator.bot)).to eq(a) }
    end

    # value-lattice.md: `T | top = top`, on static draws: `untyped` is outside the ordinary value lattice.
    it "has top as its absorbing element" do
      for_all_types(1, gradual: false) { |a| expect(combinator.union(a, combinator.top)).to eq(combinator.top) }
    end

    # § "Determinism": a normalised union fed back through normalisation is unchanged.
    # The join overlaps its operands so the inner union's members meet the outer operand's again.
    it "is idempotent as a normalisation" do
      for_all_types(3) do |a, b, c|
        joined = combinator.union(c, combinator.union(a, b), a)
        members = joined.is_a?(Rigor::Type::Union) ? joined.members : [joined]
        expect(combinator.union(*members)).to eq(joined)
      end
    end

    # § "Member absorption": absorption never changes which values the union admits, so the join still
    # accepts each operand (a `Dynamic` operand is accepted through its own arm). Draws holding an
    # `Intersection` are left out until the counterexample below is fixed.
    it "accepts each of its operands" do
      for_all_types(2) do |a, b|
        next unless intersection_free?(a, b)

        joined = combinator.union(a, b)
        expect([joined.accepts(a).trinary, joined.accepts(b).trinary]).to all(eq(Rigor::Trinary.yes))
      end
    end

    # § "Member absorption": a member beside one that absorbs it may be dropped, and the drop never loses a
    # value. Pairing each draw with a widened reading of itself reaches the absorption clauses (a float range
    # beside `Float`, element-wise tuples and hash shapes, a bare arithmetic sequence) that independent draws
    # rarely do.
    it "accepts an operand beside a wider reading of it" do
      for_all_types(1, widened: 1) do |narrow, wide|
        next unless intersection_free?(narrow, wide)

        joined = combinator.union(narrow, wide)
        expect([joined.accepts(narrow).trinary, joined.accepts(wide).trinary]).to all(eq(Rigor::Trinary.yes))
      end
    end
  end

  # The counterexample the two union-acceptance laws above leave out: an `Intersection` argument is checked
  # member by member against the union before the union's own members are asked, and no union member accepts
  # `non-empty-string` or `lowercase-string` alone, so the union answers `no` for a value it holds.
  it "accepts an intersection operand of a union" do
    skip "counterexample: (Integer | non-empty-lowercase-string).accepts(non-empty-lowercase-string) is no; see #3515"
    intersection = combinator.non_empty_lowercase_string
    joined = combinator.union(combinator.nominal_of("Integer"), intersection)
    expect(joined.accepts(intersection).trinary).to eq(Rigor::Trinary.yes)
  end

  def intersection_free?(*types)
    types.none? { |type| holds_intersection?(type) }
  end

  def holds_intersection?(type)
    children =
      case type
      when Rigor::Type::Intersection then return true
      when Rigor::Type::Union then type.members
      when Rigor::Type::Tuple then type.elements
      when Rigor::Type::HashShape then type.pairs.values
      when Rigor::Type::Nominal then type.type_args
      when Rigor::Type::Refined, Rigor::Type::Difference then [type.base]
      else []
      end
    children.any? { |child| holds_intersection?(child) }
  end

  # value-lattice.md binds `T & top = T` and `T & bot = bot` for the ordinary value lattice, which `Dynamic` is
  # outside, so the identities run on static draws.
  describe "intersection normalisation (normalization.md, value-lattice.md)" do
    it "has top as its identity" do
      for_all_types(1, gradual: false) { |a| expect(combinator.intersection(a, combinator.top)).to eq(a) }
    end

    it "has bot as its absorbing element" do
      for_all_types(1, gradual: false) do |a|
        expect(combinator.intersection(a, combinator.bot)).to eq(combinator.bot)
      end
    end

    it "is commutative" do
      for_all_types(2) do |a, b|
        expect(combinator.intersection(a, b)).to eq(combinator.intersection(b, a))
      end
    end
  end

  describe "subtyping on static types (relations-and-certainty.md)" do
    # Acceptance answers `yes` for structurally equal types before any carrier rule
    # (`Inference::Acceptance.accepts`, the structural-equality short-circuit), so this law covers that
    # short-circuit and no per-carrier logic.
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

    # The same law along chains {TypePropertyGenerator::Gen#widen} builds, each step a supertype by
    # construction: whenever both steps are proven, so is the composite.
    it "is transitive along widening chains" do
      for_all_types(1, gradual: false, widened: 2) do |bottom, middle, top_type|
        next unless middle.accepts(bottom).yes? && top_type.accepts(middle).yes?

        expect(top_type.accepts(bottom).trinary).to eq(Rigor::Trinary.yes)
      end
    end
  end

  # relations-and-certainty.md: subtyping is value-set inclusion, and `yes` and `no` are reserved for proven
  # results. So for a literal value and a type whose membership Ruby decides (a core class, an integer or float
  # range, a literal, a union of those), `yes` means Ruby says member and `no` means Ruby says not; `maybe` is
  # free either way. This is the refusal side the laws above do not reach.
  describe "acceptance soundness against Ruby membership" do
    def ruby_member?(type, value)
      case type
      when Rigor::Type::Union then type.members.any? { |member| ruby_member?(member, value) }
      when Rigor::Type::Nominal then value.is_a?(Object.const_get(type.class_name))
      when Rigor::Type::IntegerRange then value.is_a?(Integer) && value.between?(type.lower, type.upper)
      when Rigor::Type::FloatRange
        value.is_a?(Float) && Range.new(type.min, type.max, type.exclude_end?).cover?(value)
      when Rigor::Type::Constant then value.instance_of?(type.value.class) && value == type.value
      else raise ArgumentError, "no Ruby membership for #{type.describe(:short)}"
      end
    end

    it "agrees with Ruby on every yes and no" do
      gen = TypePropertyGenerator::Gen.new(Random.new(TypePropertyGenerator.seed))
      verdicts = Hash.new(0)
      TypePropertyGenerator::CASES.times do
        type = gen.membership_type
        value = gen.member_value
        result = type.accepts(combinator.constant_of(value))
        verdicts[result.trinary] += 1
        next if result.maybe?

        expect(result.yes?).to eq(ruby_member?(type, value)),
                               "#{type.describe(:short)} accepts #{value.inspect}: #{result.trinary.inspect}, " \
                               "Ruby membership #{ruby_member?(type, value)}, " \
                               "RIGOR_PROPERTY_SEED=#{TypePropertyGenerator.seed}"
      end
      expect([verdicts[Rigor::Trinary.yes], verdicts[Rigor::Trinary.no]]).to all(be_positive)
    end
  end

  # internal-type-api.md § "Identity and Immutability": frozen, structural equality, and `==` / `eql?` /
  # `hash` in agreement, checked on two copies of each type built as distinct objects.
  describe "identity" do
    it "builds frozen types whose equal copies agree on ==, eql? and hash" do
      for_all_types(1, twin: true) do |a, b|
        expect([a.frozen?, a == b, a.eql?(b), a.hash == b.hash]).to eq([true, true, true, true])
      end
    end
  end
end
