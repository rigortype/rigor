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

    SEQUENCE = "Enumerator::ArithmeticSequence"
    NOMINALS = %w[Integer Float String Symbol NilClass TrueClass Numeric Comparable Object Array Hash].freeze
    # `0.0`, `-0.0` and NaN: the Float values whose `Constant` identity is stricter than Ruby `==` (#1513).
    LITERALS = [0, 1, -1, 7, 1.0, 1.5, 0.0, -0.0, Float::NAN, "", "a", "B", :sym, :other, nil, true, false].freeze

    def initialize(random, gradual: true)
      @random = random
      @gradual = gradual
    end

    def type(depth = 2)
      return leaf if depth <= 0 || @random.rand(3).zero?

      case @random.rand(5)
      when 0 then C.tuple_of(*Array.new(@random.rand(1..2)) { type(depth - 1) })
      when 1 then hash_shape(depth - 1)
      when 2 then C.nominal_of("Array", type_args: [type(depth - 1)])
      when 3 then C.nominal_of("Hash", type_args: [type(depth - 1), type(depth - 1)])
      else C.union(*Array.new(@random.rand(2..3)) { type(depth - 1) })
      end
    end

    # A closed shape of one or two keys; with two, `b` is optional half the time.
    def hash_shape(depth)
      pairs = { a: type(depth), b: type(depth) }.first(@random.rand(1..2)).to_h
      return C.hash_shape_of(pairs) unless pairs.size == 2 && @random.rand(2).zero?

      C.hash_shape_of(pairs, optional_keys: [:b])
    end

    def leaf
      builders = LEAVES
      builders = builders.reject { |name| name == :dynamic } unless @gradual
      send(:"leaf_#{builders[@random.rand(builders.size)]}")
    end

    # A type that holds every value of `type`, one step up: a literal's class, a range's or a refinement's
    # base, a bare `Enumerator::ArithmeticSequence` over one with an element, or a tuple, hash shape, array
    # or union with one component widened the same way. Composing `widen` builds subtype chains, which
    # independent draws rarely produce, and pairs a union member with one that absorbs it
    # (normalization.md § "Member absorption"). `top` where no step is known.
    def widen(type)
      case type
      when Rigor::Type::Constant then type.value.nil? ? C.nominal_of("NilClass") : C.nominal_of(type.value.class)
      when Rigor::Type::IntegerRange then C.nominal_of("Integer")
      when Rigor::Type::FloatRange then C.nominal_of("Float")
      when Rigor::Type::Refined, Rigor::Type::Difference then type.base
      when Rigor::Type::Tuple then C.tuple_of(*widen_one(type.elements))
      when Rigor::Type::HashShape then widen_hash_shape(type)
      when Rigor::Type::Union then C.union(*widen_one(type.members))
      when Rigor::Type::Nominal then widen_nominal(type)
      else C.top
      end
    end

    # The literals whose membership Ruby decides without Rigor's stricter Float identity: no signed zero, no NaN.
    MEMBERSHIP_LITERALS = (LITERALS - [0.0, -0.0]).reject { |value| value.is_a?(Float) && value.nan? }.freeze

    # A value for the membership law, and a type whose membership Ruby can decide for it: a bare nominal core
    # class, an integer or float range, a literal, or a union of those.
    def member_value = pick(MEMBERSHIP_LITERALS)

    def membership_type
      return C.union(*Array.new(@random.rand(2..3)) { membership_leaf }) if @random.rand(3).zero?

      membership_leaf
    end

    LEAVES = %i[nominal nominal literal literal literal range refinement sequence singleton top bot dynamic].freeze
    private_constant :LEAVES

    private

    def pick(list) = list[@random.rand(list.size)]

    def membership_leaf
      case @random.rand(3)
      when 0 then leaf_nominal
      when 1 then leaf_range
      else C.constant_of(member_value)
      end
    end

    def widen_one(types)
      index = @random.rand(types.size)
      types.each_with_index.map { |type, at| at == index ? widen(type) : type }
    end

    def widen_nominal(type)
      return C.top if type.type_args.empty?

      case type.class_name
      when SEQUENCE then C.nominal_of(SEQUENCE)
      when "Array", "Hash" then C.nominal_of(type.class_name, type_args: widen_one(type.type_args))
      else C.top
      end
    end

    # The same spine (key set and key policy) with one value widened.
    def widen_hash_shape(shape)
      C.hash_shape_of(shape.pairs.keys.zip(widen_one(shape.pairs.values)).to_h,
                      required_keys: shape.required_keys, optional_keys: shape.optional_keys,
                      read_only_keys: shape.read_only_keys, extra_keys: shape.extra_keys)
    end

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
      pick([C.non_empty_string, C.non_zero_int, C.lowercase_string, C.uppercase_string, C.numeric_string,
            C.non_empty_lowercase_string])
    end

    # The one generic nominal normalisation joins (#1794): two element-carrying sequences merge, and a bare
    # sequence absorbs one with an element.
    def leaf_sequence
      return C.nominal_of(SEQUENCE) if @random.rand(3).zero?

      C.nominal_of(SEQUENCE, type_args: [pick([C.nominal_of("Integer"), C.nominal_of("Float"), C.constant_of(1)])])
    end

    def leaf_dynamic
      @random.rand(2).zero? ? C.untyped : C.dynamic(leaf_nominal)
    end
  end

  # Runs `CASES` draws of `arity` types each and yields them. On a failure the message names the seed, the
  # case index and every drawn type, so `RIGOR_PROPERTY_SEED=<seed>` replays it.
  #
  # `twin: true` also yields, after the draws, a second copy of each built by a generator on the same seed:
  # equal to it and a distinct object, so a law cannot pass on `equal?` alone. `widened: n` yields after those a
  # chain of `n` successive {Gen#widen}s of the first draw, from a generator of its own so the draws stay in step
  # with the twin's.
  def for_all_types(arity, gradual: true, depth: 2, twin: false, widened: 0)
    seed = TypePropertyGenerator.seed
    gens = [seed, (seed if twin), seed + 1].map { |each_seed| each_seed && Gen.new(Random.new(each_seed), gradual:) }
    TypePropertyGenerator::CASES.times do |index|
      types = draw_property_case(*gens, arity, depth, widened)
      begin
        yield(*types)
      rescue RSpec::Expectations::ExpectationNotMetError => e
        drawn = types.map { |type| type.describe(:short) }.join(" ; ")
        raise e.class, "#{e.message}\n  property case #{index}, RIGOR_PROPERTY_SEED=#{seed}, types: #{drawn}"
      end
    end
  end

  private

  def draw_property_case(gen, twin_gen, widen_gen, arity, depth, widened)
    types = Array.new(arity) { gen.type(depth) }
    types += Array.new(arity) { twin_gen.type(depth) } if twin_gen
    chain = [types.first]
    widened.times { chain << widen_gen.widen(chain.last) }
    types + chain.drop(1)
  end
end
