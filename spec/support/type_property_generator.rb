# frozen_string_literal: true

# Issue #3512 — a seeded random generator of `Rigor::Type` carriers for the property specs in
# `spec/rigor/type/algebra_properties_spec.rb`. No gem: a `Random` with a fixed default seed, overridable by
# `RIGOR_PROPERTY_SEED`, so a failure replays exactly. Every type is built through `Type::Combinator`, the
# production construction path, from the carrier kinds the engine infers: nominal core classes (bare and
# generic), literal constants, nil and booleans, integer and float ranges, the imported refinements, class
# singletons, tuples, hash shapes, unions, `top`, `bot` and `Dynamic`.
module TypePropertyGenerator
  DEFAULT_SEED = 3512
  CASES = Integer(ENV.fetch("RIGOR_PROPERTY_CASES", "200"))

  def self.seed
    Integer(ENV.fetch("RIGOR_PROPERTY_SEED", DEFAULT_SEED.to_s))
  end

  # Draws types from one `Random`. `gradual: false` leaves out every `Dynamic`, at any depth, for the laws
  # the specification binds only on static types.
  class Gen
    C = Rigor::Type::Combinator

    NOMINALS = %w[Integer Float String Symbol NilClass TrueClass Numeric Comparable Object Array Hash].freeze
    # `0.0`, `-0.0` and NaN: the Float values whose `Constant` identity is stricter than Ruby `==` (#1513).
    LITERALS = [0, 1, -1, 7, 1.0, 1.5, 0.0, -0.0, Float::NAN, "", "a", "B", :sym, :other, nil, true, false].freeze

    def initialize(random, gradual: true)
      @random = random
      @gradual = gradual
    end

    def type(depth = 2)
      return leaf if depth <= 0 || @random.rand(3).zero?

      case @random.rand(4)
      when 0 then C.tuple_of(*Array.new(@random.rand(1..2)) { type(depth - 1) })
      when 1 then C.hash_shape_of({ a: type(depth - 1), b: type(depth - 1) }.first(@random.rand(1..2)).to_h)
      when 2 then C.nominal_of("Array", type_args: [type(depth - 1)])
      else C.union(*Array.new(@random.rand(2..3)) { type(depth - 1) })
      end
    end

    def leaf
      builders = LEAVES
      builders = builders.reject { |name| name == :dynamic } unless @gradual
      send(:"leaf_#{builders[@random.rand(builders.size)]}")
    end

    LEAVES = %i[nominal nominal literal literal literal range refinement sequence singleton top bot dynamic].freeze
    private_constant :LEAVES

    private

    def pick(list) = list[@random.rand(list.size)]

    def leaf_nominal = C.nominal_of(pick(NOMINALS))
    def leaf_literal = C.constant_of(pick(LITERALS))
    def leaf_singleton = C.singleton_of(pick(%w[String Integer Object]))
    def leaf_top = C.top
    def leaf_bot = C.bot

    def leaf_range
      pick([C.integer_range(0, 5), C.integer_range(-3, 3), C.positive_int, C.non_negative_int,
            C.float_range(0.0, 1.0), C.non_nan_float])
    end

    def leaf_refinement
      pick([C.non_empty_string, C.non_zero_int, C.lowercase_string, C.uppercase_string, C.numeric_string])
    end

    # The one generic nominal normalisation joins (#1794): two element-carrying sequences merge, and a bare
    # sequence absorbs one with an element.
    def leaf_sequence
      return C.nominal_of(SEQUENCE) if @random.rand(3).zero?

      C.nominal_of(SEQUENCE, type_args: [pick([C.nominal_of("Integer"), C.nominal_of("Float"), C.constant_of(1)])])
    end

    SEQUENCE = "Enumerator::ArithmeticSequence"

    def leaf_dynamic
      @random.rand(2).zero? ? C.untyped : C.dynamic(leaf_nominal)
    end
  end

  # Runs `CASES` draws of `arity` types each and yields them. On a failure the message names the seed, the
  # case index and every drawn type, so `RIGOR_PROPERTY_SEED=<seed>` replays it.
  def for_all_types(arity, gradual: true, depth: 2)
    random = Random.new(TypePropertyGenerator.seed)
    gen = Gen.new(random, gradual: gradual)
    TypePropertyGenerator::CASES.times do |index|
      types = Array.new(arity) { gen.type(depth) }
      begin
        yield(*types)
      rescue RSpec::Expectations::ExpectationNotMetError => e
        drawn = types.map { |type| type.describe(:short) }.join(" ; ")
        raise e.class, "#{e.message}\n  property case #{index}, RIGOR_PROPERTY_SEED=#{TypePropertyGenerator.seed}, " \
                       "types: #{drawn}"
      end
    end
  end
end
