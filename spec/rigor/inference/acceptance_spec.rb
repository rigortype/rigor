# frozen_string_literal: true

require "spec_helper"

# Each `Rigor::Type` carrier sampled against its own class, for the #4424 guard below.
def acceptance_carrier_samples
  t = Rigor::Type::Combinator
  string = t.nominal_of("String")
  one = t.constant_of(1)
  {
    Rigor::Type::Bot => [t.bot, "Object"],
    Rigor::Type::Constant => [one, "Integer"],
    Rigor::Type::IntegerRange => [t.integer_range(1, 2), "Integer"],
    Rigor::Type::FloatRange => [t.float_range(0.0, 1.0), "Float"],
    Rigor::Type::Singleton => [t.singleton_of("String"), "Class"],
    Rigor::Type::DataClass => [t.data_class_of(members: [:x]), "Class"],
    Rigor::Type::StructClass => [t.struct_class_of(members: [:x]), "Class"],
    Rigor::Type::Dynamic => [t.untyped, "Object"],
    Rigor::Type::Nominal => [string, "String"],
    Rigor::Type::Tuple => [t.tuple_of(one), "Array"],
    Rigor::Type::HashShape => [t.hash_shape_of({ k: one }), "Hash"],
    Rigor::Type::Union => [t.union(t.nominal_of("Integer"), t.nominal_of("Float")), "Numeric"],
    Rigor::Type::Intersection => [t.intersection(t.tuple_of(one), t.nominal_of("Comparable")), "Array"],
    Rigor::Type::Difference => [t.non_empty_string, "String"],
    Rigor::Type::Refined => [t.lowercase_string, "String"],
    Rigor::Type::Maybe => [t.maybe_of(string), "Maybe"],
    Rigor::Type::Result => [t.result_of(string, string), "Result"],
    Rigor::Type::BoundMethod => [t.bound_method_of(string, :upcase), "Method"],
    Rigor::Type::DataInstance => [t.data_instance_of(members: { x: one }), "Data"],
    Rigor::Type::StructInstance => [t.struct_instance_of(members: { x: one }), "Struct"]
  }
end

# `Top` is every value and has no class. `Interface` is only ever a `Dynamic`'s facet (ADR-130 WD1).
ACCEPTANCE_CLASSLESS = [Rigor::Type::Top, Rigor::Type::Interface].freeze
# Known to be rejected against its own bound: #4432.
ACCEPTANCE_KNOWN_EXCEPTIONS = [Rigor::Type::App].freeze

RSpec.describe Rigor::Inference::Acceptance do
  # The acceptance dispatch matrix needs many short-lived type carriers, but they are all immutable flyweights or simple
  # structural objects. Using `let` for each would trip RSpec/MultipleMemoizedHelpers, so we expose them as plain helper
  # methods on the example group. The thin value objects make any per-call construction cost negligible.
  def top = Rigor::Type::Combinator.top
  def bot = Rigor::Type::Combinator.bot
  def dyn_top = Rigor::Type::Combinator.untyped
  def int_nominal = Rigor::Type::Combinator.nominal_of(Integer)
  def str_nominal = Rigor::Type::Combinator.nominal_of(String)
  def numeric_nominal = Rigor::Type::Combinator.nominal_of(Numeric)
  def float_nominal = Rigor::Type::Combinator.nominal_of(Float)
  def int_singleton = Rigor::Type::Combinator.singleton_of(Integer)
  def str_singleton = Rigor::Type::Combinator.singleton_of(String)
  def int_constant = Rigor::Type::Combinator.constant_of(1)
  def str_constant = Rigor::Type::Combinator.constant_of("hi")

  def int_or_str
    Rigor::Type::Combinator.union(int_nominal, str_nominal)
  end

  def accepts(self_type, other_type, mode: :gradual)
    described_class.accepts(self_type, other_type, mode: mode)
  end

  describe "Top" do
    it "accepts every other type" do
      [bot, dyn_top, int_nominal, int_singleton, int_constant, int_or_str].each do |other|
        expect(accepts(top, other)).to be_yes
      end
    end
  end

  describe "Bot" do
    it "accepts only Bot" do
      expect(accepts(bot, bot)).to be_yes
      expect(accepts(bot, int_nominal)).to be_no
    end
  end

  describe "Dynamic[T] in gradual mode" do
    it "accepts every concrete type" do
      [int_nominal, int_singleton, int_constant, int_or_str, top].each do |other|
        expect(accepts(dyn_top, other)).to be_yes
      end
    end
  end

  describe "Nominal" do
    it "accepts the exact same nominal" do
      expect(accepts(int_nominal, int_nominal)).to be_yes
    end

    it "accepts a subclass via Ruby hierarchy" do
      # Integer < Numeric
      expect(accepts(numeric_nominal, int_nominal)).to be_yes
    end

    it "rejects an unrelated nominal" do
      expect(accepts(int_nominal, str_nominal)).to be_no
    end

    it "accepts a Constant whose value is_a?(class)" do
      expect(accepts(int_nominal, int_constant)).to be_yes
      expect(accepts(numeric_nominal, int_constant)).to be_yes
    end

    it "rejects a Constant whose value is not_a?(class)" do
      expect(accepts(str_nominal, int_constant)).to be_no
    end

    it "rejects a Singleton" do
      expect(accepts(int_nominal, int_singleton)).to be_no
    end

    it "is no when target is unresolvable but actual's ancestor chain excludes it" do
      # When the target's Ruby class is not loaded (e.g. a stdlib gem like `bigdecimal` that rigor's own process never
      # `require`s) but the actual side IS loaded, the actual's ancestor chain is authoritative. `Integer.ancestors`
      # does not contain "Definitely::Not::A::Real::Class", so the subtype relation is definitively `:no` — not the
      # conservative `:maybe` it used to be. Required to keep the `OverloadSelector` from picking `Integer#+(BigDecimal)
      # -> BigDecimal` over `Integer#+(Integer) -> Integer` when the bigdecimal RBS reopen puts the BigDecimal arm first
      # in the overload list.
      unresolved = Rigor::Type::Combinator.nominal_of("Definitely::Not::A::Real::Class")
      expect(accepts(unresolved, int_nominal)).to be_no
    end

    it "is maybe when neither side resolves to a Ruby class" do
      # Two user-defined classes neither side can load. Without an ancestor chain to fall back on we keep the
      # conservative `:maybe` answer.
      left = Rigor::Type::Combinator.nominal_of("Definitely::Not::A::Real::Class")
      right = Rigor::Type::Combinator.nominal_of("Also::Not::Real")
      expect(accepts(left, right)).to be_maybe
    end
  end

  describe "a class whose host ancestry disagrees with its RBS ancestry (#3321)" do
    # The `tempfile` library defines `Tempfile < Delegator`, while the RBS Rigor reads declares `class Tempfile < File`.
    # The analyzer process requires `tempfile` itself, so its live class hierarchy must not refute `Tempfile <= IO`.
    before { require "tempfile" }

    def nominal(name) = Rigor::Type::Combinator.nominal_of(name)
    def singleton(name) = Rigor::Type::Combinator.singleton_of(name)

    it "does not refute Tempfile against IO or File from the host hierarchy" do
      expect(accepts(nominal("IO"), nominal("Tempfile"))).not_to be_no
      expect(accepts(nominal("File"), nominal("Tempfile"))).not_to be_no
      expect(accepts(singleton("IO"), singleton("Tempfile"))).not_to be_no
    end

    it "still refutes a Tempfile or Random against a class neither hierarchy reaches" do
      expect(accepts(int_nominal, nominal("Tempfile"))).to be_no
      expect(accepts(str_nominal, nominal("Tempfile"))).to be_no
      expect(accepts(int_nominal, nominal("Random"))).to be_no
      expect(accepts(nominal("IO"), int_nominal)).to be_no
    end

    it "keeps refuting Random against an unrelated arm, so overload selection is unchanged" do
      expect(accepts(Rigor::Type::Combinator.nominal_of("Symbol"), nominal("Random"))).to be_no
    end
  end

  describe "Singleton" do
    it "accepts the same singleton" do
      expect(accepts(int_singleton, int_singleton)).to be_yes
    end

    it "accepts a singleton of a subclass via Ruby hierarchy" do
      numeric_singleton = Rigor::Type::Combinator.singleton_of(Numeric)
      expect(accepts(numeric_singleton, int_singleton)).to be_yes
    end

    it "rejects a singleton of an unrelated class" do
      expect(accepts(int_singleton, str_singleton)).to be_no
    end

    it "rejects a Nominal (different value kind)" do
      expect(accepts(int_singleton, int_nominal)).to be_no
    end

    it "rejects a Constant" do
      expect(accepts(int_singleton, int_constant)).to be_no
    end

    # Issue #2855 — the call-site rule withholds this `no`; acceptance keeps it so overload selection is unchanged.
    it "rejects a Class nominal (a supertype of the class objects, not a subtype)" do
      expect(accepts(int_singleton, Rigor::Type::Combinator.nominal_of("Class"))).to be_no
    end
  end

  describe ".class_or_module_nominal?" do
    it "answers true for an unparameterised Class or Module nominal" do
      %w[Class Module].each do |name|
        expect(described_class.class_or_module_nominal?(Rigor::Type::Combinator.nominal_of(name))).to be(true), name
      end
    end

    it "answers false for the any-value nominals, an unrelated nominal, a parameterised Class and a Singleton" do
      class_of_int = Rigor::Type::Combinator.nominal_of("Class", type_args: [int_nominal])
      any_values = %w[Object BasicObject Kernel].map { |name| Rigor::Type::Combinator.nominal_of(name) }
      [*any_values, int_nominal, class_of_int, int_singleton].each do |type|
        expect(described_class.class_or_module_nominal?(type)).to be(false), type.describe
      end
    end
  end

  describe "Nominal acceptance of Constant with an unloadable target" do
    # Regression: when `Nominal[BigDecimal]` (target unloadable because rigor's process never requires `bigdecimal`)
    # checks acceptance of `Constant<1>` (value class Integer), the answer MUST be `:no` so the `OverloadSelector`
    # cannot pick `Integer#+(BigDecimal) -> BigDecimal` over `Integer#+(Integer) -> Integer`. Previously this answered
    # `:maybe` (resolve_class fallback) and the BigDecimal arm — which the bigdecimal stdlib RBS reopens at the FRONT of
    # `Integer#+` — won by overload-list position, polluting the inferred type of plain Integer arithmetic.
    it "answers :no when the target is unloadable but the constant's value class excludes it" do
      bd_nominal = Rigor::Type::Combinator.nominal_of("BigDecimal")
      expect(accepts(bd_nominal, int_constant)).to be_no
    end

    it "answers :yes when the target is unloadable but the constant's value class ancestors include it" do
      # `Numeric` IS loadable so this routes through `is_a?` — asserted here to make the assignment of behavior clear:
      # the ancestor fallback only kicks in when the target Ruby class can't be resolved.
      expect(accepts(numeric_nominal, int_constant)).to be_yes
    end
  end

  describe "Nominal[Range, [T]] acceptance of a Constant<Range>" do
    # Issue #833 — the one exception to "type args are ignored for a Constant". The engine builds
    # `Constant<Range>` only from static endpoints, so `Range[T]` CAN be refuted from the literal. Without
    # it, `Nominal[Range, [Integer]]` accepted `0.0...1.0` and `Kernel#rand`'s `(::Range[Integer]) ->
    # Integer?` arm won pass 1 by declaration order for a Float range.
    def range_nominal(*args) = Rigor::Type::Combinator.nominal_of("Range", type_args: args)
    def range_constant(value) = Rigor::Type::Combinator.constant_of(value)

    it "rejects a Float-endpoint range under Range[Integer]" do
      expect(accepts(range_nominal(int_nominal), range_constant(0.0...1.0))).to be_no
    end

    it "accepts an Integer-endpoint range under Range[Integer]" do
      expect(accepts(range_nominal(int_nominal), range_constant(1..6))).to be_yes
    end

    it "accepts an endless Integer range under Range[Integer]" do
      # A missing endpoint contributes nothing: `(1..)` inhabits `Range[T]` for every T that admits 1.
      expect(accepts(range_nominal(int_nominal), range_constant(Range.new(1, nil)))).to be_yes
    end

    it "accepts a Float-endpoint range under Range[Float]" do
      expect(accepts(range_nominal(float_nominal), range_constant(0.0...1.0))).to be_yes
    end

    it "rejects an Integer-endpoint range under Range[Float]" do
      expect(accepts(range_nominal(float_nominal), range_constant(1..6))).to be_no
    end

    it "accepts a beginless Integer range under Range[Integer?]" do
      # `Range[Integer?]` is core RBS's spelling of the slicing parameter (`Array#[]`), so this arm keeps
      # accepting the endless and beginless literals real code passes it.
      nilable = Rigor::Type::Combinator.union(int_nominal, Rigor::Type::Combinator.constant_of(nil))
      expect(accepts(range_nominal(nilable), range_constant(Range.new(nil, 5)))).to be_yes
      expect(accepts(range_nominal(nilable), range_constant(0..1))).to be_yes
    end

    it "keeps accepting every Constant<Range> under a raw Range" do
      [0.0...1.0, 1..6, "a".."z"].each do |value|
        expect(accepts(Rigor::Type::Combinator.nominal_of("Range"), range_constant(value))).to be_yes
      end
    end

    it "keeps accepting a range with no endpoint at all" do
      expect(accepts(range_nominal(int_nominal), range_constant(Range.new(nil, nil)))).to be_yes
    end

    it "rejects a mixed-endpoint range under both Range[Integer] and Range[Float]" do
      # The known coarse spot, recorded rather than special-cased: `1.0..2` satisfies neither arm, so
      # overload selection falls through to its gradual pass and the first-overload fallback as before.
      expect(accepts(range_nominal(int_nominal), range_constant(1.0..2))).to be_no
      expect(accepts(range_nominal(float_nominal), range_constant(1.0..2))).to be_no
    end

    it "accepts anything under Range[untyped]" do
      # `Comparable#clamp`'s `Range[A]` translates its unbound variable this way; the arm must stay open.
      expect(accepts(range_nominal(dyn_top), range_constant(0.0...1.0))).to be_yes
    end
  end

  describe "Constant" do
    it "accepts only structurally equal constants" do
      expect(accepts(int_constant, Rigor::Type::Combinator.constant_of(1))).to be_yes
    end

    it "rejects different values" do
      expect(accepts(int_constant, Rigor::Type::Combinator.constant_of(2))).to be_no
    end

    it "rejects different value classes" do
      expect(accepts(int_constant, Rigor::Type::Combinator.constant_of(1.0))).to be_no
    end

    it "rejects a Nominal carrier" do
      expect(accepts(int_constant, int_nominal)).to be_no
    end

    # `Array.new(n, false)` is `Array[FalseClass]`; a declared `-> Array[bool]` must take it.
    it "accepts the nominal of the class whose only instance it is" do
      c = Rigor::Type::Combinator
      expect(accepts(c.constant_of(false), c.nominal_of("FalseClass"))).to be_yes
      expect(accepts(c.constant_of(true), c.nominal_of("TrueClass"))).to be_yes
      expect(accepts(c.constant_of(nil), c.nominal_of("NilClass"))).to be_yes
      expect(accepts(c.union(c.constant_of(true), c.constant_of(false)), c.nominal_of("FalseClass"))).to be_yes
    end

    it "keeps rejecting the other singleton classes" do
      c = Rigor::Type::Combinator
      expect(accepts(c.constant_of(true), c.nominal_of("FalseClass"))).to be_no
      expect(accepts(c.constant_of(false), c.nominal_of("NilClass"))).to be_no
      expect(accepts(c.constant_of(nil), c.nominal_of("Foo::NilClass"))).to be_no
    end

    it "lets overload selection reach a literal arm for the matching nominal" do
      c = Rigor::Type::Combinator
      env = Rigor::Environment.for_project(libraries: [], signature_paths: [])
      true_class = c.nominal_of("TrueClass")
      method = env.rbs_loader.instance_definition("TrueClass").methods[:&]
      picked = Rigor::Inference::MethodDispatcher::OverloadSelector.select(
        method, arg_types: [c.nominal_of("FalseClass")], self_type: true_class, instance_type: true_class,
                environment: env
      )
      expect(picked.type.return_type.to_s).to eq("false")
    end
  end

  describe "Union" do
    it "accepts when at least one member accepts" do
      expect(accepts(int_or_str, int_constant)).to be_yes
      expect(accepts(int_or_str, str_constant)).to be_yes
    end

    it "rejects when no member accepts" do
      sym_constant = Rigor::Type::Combinator.constant_of(:foo)
      expect(accepts(int_or_str, sym_constant)).to be_no
    end

    it "is maybe when no member proves yes but some member is maybe" do
      # Both sides unresolvable so the Nominal acceptance can only answer `:maybe` — the ancestor-chain fallback that
      # collapsed the single-unresolved case to `:no` (see the Nominal spec immediately above) needs an authoritative
      # actual side, and a Nominal-vs-Nominal pair where the actual is also user-defined leaves us with no chain to
      # consult. The Union-merge then surfaces that `:maybe`.
      left = Rigor::Type::Combinator.nominal_of("Definitely::Not::A::Real::Class")
      right = Rigor::Type::Combinator.nominal_of("Also::Not::Real")
      union = Rigor::Type::Combinator.union(left, str_nominal)
      expect(accepts(union, right)).to be_maybe
    end

    # #3515: a union is asked for the whole intersection, not only for each of the intersection's members, which
    # no union member below accepts alone.
    describe "an Intersection argument" do
      def nel_string = Rigor::Type::Combinator.non_empty_lowercase_string

      def narrower_intersection
        c = Rigor::Type::Combinator
        c.intersection(c.non_empty_string, c.lowercase_string, c.numeric_string)
      end

      def int_or(type) = Rigor::Type::Combinator.union(int_nominal, type)

      it "is accepted by a union holding a member equal to it" do
        expect(accepts(int_or(nel_string), nel_string)).to be_yes
      end

      it "is accepted by a union holding a supertype of it" do
        expect(accepts(int_or(nel_string), narrower_intersection)).to be_yes
      end

      it "is accepted by an intersection that holds it" do
        expect(accepts(nel_string, narrower_intersection)).to be_yes
      end

      it "is accepted in a covariant position of a tuple and a union" do
        c = Rigor::Type::Combinator
        param = c.tuple_of(int_nominal, int_or(nel_string))
        arg = c.tuple_of(int_constant, c.union(int_constant, nel_string))
        expect(accepts(param, arg)).to be_yes
      end

      it "is accepted as the element of a generic Array" do
        c = Rigor::Type::Combinator
        param = c.nominal_of("Array", type_args: [int_or(nel_string)])
        expect(accepts(param, c.tuple_of(nel_string))).to be_yes
      end

      it "is still rejected by a union holding neither it nor a supertype" do
        c = Rigor::Type::Combinator
        expect(accepts(int_or(c.uppercase_string), nel_string)).to be_no
      end
    end

    it "self.accepts(Union[A,B]) requires every member to be accepted" do
      union = Rigor::Type::Combinator.union(int_nominal, str_nominal)
      expect(accepts(top, union)).to be_yes
      expect(accepts(int_nominal, union)).to be_no
    end
  end

  describe "Bot/Dynamic short-circuits" do
    it "always accepts Bot regardless of self" do
      [int_nominal, str_nominal, int_constant, int_or_str].each do |self_type|
        expect(accepts(self_type, bot)).to be_yes
      end
    end

    it "accepts a Dynamic argument under gradual mode regardless of self" do
      [int_nominal, str_singleton, int_constant, int_or_str].each do |self_type|
        expect(accepts(self_type, dyn_top)).to be_yes
      end
    end
  end

  describe "modes" do
    it "raises ArgumentError for unsupported modes" do
      expect { accepts(int_nominal, int_constant, mode: :strict) }
        .to raise_error(ArgumentError, /not implemented/)
    end
  end

  describe "generics (Slice 4 phase 2d)" do
    def array_of(*type_args)
      Rigor::Type::Combinator.nominal_of(Array, type_args: type_args)
    end

    it "is lenient when self has no type_args (raw form accepts any instantiation)" do
      raw = Rigor::Type::Combinator.nominal_of(Array)
      applied = array_of(int_nominal)
      expect(accepts(raw, applied)).to be_yes
    end

    it "is maybe when other has no type_args (other is raw, self is applied)" do
      applied = array_of(int_nominal)
      raw = Rigor::Type::Combinator.nominal_of(Array)
      expect(accepts(applied, raw)).to be_maybe
    end

    it "yes when applied generics agree element-wise" do
      a = array_of(int_nominal)
      b = array_of(int_nominal)
      expect(accepts(a, b)).to be_yes
    end

    it "no when applied generics differ on a non-subtype element" do
      a = array_of(int_nominal)
      b = array_of(str_nominal)
      expect(accepts(a, b)).to be_no
    end

    it "yes when an element is covariantly accepted (Numeric accepts Integer)" do
      a = array_of(numeric_nominal)
      b = array_of(int_nominal)
      expect(accepts(a, b)).to be_yes
    end

    it "no on type_args arity mismatch" do
      a = array_of(int_nominal)
      b = array_of(int_nominal, str_nominal)
      expect(accepts(a, b)).to be_no
    end

    it "still rejects when the class names disagree" do
      a = array_of(int_nominal)
      b = Rigor::Type::Combinator.nominal_of(Hash, type_args: [int_nominal])
      expect(accepts(a, b)).to be_no
    end

    # Parametrized-ancestor projection: `Hash[K, V]` is `Enumerable[[K, V]]` per RBS (`include Enumerable[[K, V]]` in
    # Hash's class body). Without projection the arity check would reject because Hash carries two type_args and
    # Enumerable only one; with projection the actual is rewritten to `Enumerable [Tuple[K, V]]` and the element-wise
    # covariance succeeds. Surfaced on Discourse via `URI.encode_www_form(hash)` calls that the parameter binder
    # previously flagged as type mismatches.
    it "accepts Hash[K, V] against Enumerable[Tuple[K, V]] via ancestor projection" do
      tuple = Rigor::Type::Combinator.tuple_of(
        Rigor::Type::Combinator.nominal_of(Symbol),
        int_nominal
      )
      enum = Rigor::Type::Combinator.nominal_of(Enumerable, type_args: [tuple])
      hash = Rigor::Type::Combinator.nominal_of(
        Hash,
        type_args: [Rigor::Type::Combinator.nominal_of(Symbol), int_nominal]
      )
      expect(accepts(enum, hash)).to be_yes
    end

    it "still rejects Hash[K, V] vs Enumerable[T] when the projected Tuple is rejected" do
      enum_str_pair = Rigor::Type::Combinator.nominal_of(
        Enumerable,
        type_args: [
          Rigor::Type::Combinator.tuple_of(str_nominal, str_nominal)
        ]
      )
      hash_int = Rigor::Type::Combinator.nominal_of(
        Hash,
        type_args: [int_nominal, int_nominal]
      )
      expect(accepts(enum_str_pair, hash_int)).to be_no
    end

    # Issue #1794 — `Enumerator::ArithmeticSequence[E]` carries only the element of its `Enumerator[Numeric, void]`
    # superclass, so a two-argument `Enumerator` compares the element against the `void` (`top`) `Return` RBS gives.
    it "projects an arithmetic sequence's element onto a two-argument Enumerator" do
      seq = Rigor::Type::Combinator.nominal_of("Enumerator::ArithmeticSequence", type_args: [int_nominal])
      enum = ->(*args) { Rigor::Type::Combinator.nominal_of("Enumerator", type_args: args) }
      expect(accepts(enum.call(int_nominal, Rigor::Type::Combinator.untyped), seq)).to be_yes
      expect(accepts(enum.call(int_nominal, Rigor::Type::Combinator.top), seq)).to be_yes
      expect(accepts(enum.call(int_nominal), seq)).to be_yes
      expect(accepts(enum.call(str_nominal, Rigor::Type::Combinator.untyped), seq)).to be_no
    end

    # Issue #4161 — `Enumerator[E, R]` is an `Enumerable[E]`; `R` is what `each` returns, not an element.
    it "projects an Enumerator's element onto Enumerable" do
      enumerable = ->(arg) { Rigor::Type::Combinator.nominal_of(Enumerable, type_args: [arg]) }
      %w[Enumerator Enumerator::Lazy].each do |name|
        actual = Rigor::Type::Combinator.nominal_of(name, type_args: [int_nominal, str_nominal])
        expect(accepts(enumerable.call(int_nominal), actual)).to be_yes, name
        expect(accepts(enumerable.call(str_nominal), actual)).to be_no, name
      end
    end

    it "projects a chain's element onto a two-argument Enumerator" do
      chain = Rigor::Type::Combinator.nominal_of("Enumerator::Chain", type_args: [int_nominal])
      enum = ->(arg) { Rigor::Type::Combinator.nominal_of("Enumerator", type_args: [arg, Rigor::Type::Combinator.top]) }
      expect(accepts(enum.call(int_nominal), chain)).to be_yes
      expect(accepts(enum.call(str_nominal), chain)).to be_no
    end
  end

  describe "Tuple acceptance (Slice 5 phase 1)" do
    def tuple_of(*elems)
      Rigor::Type::Combinator.tuple_of(*elems)
    end

    it "accepts Tuple of equal arity element-wise (covariant)" do
      a = tuple_of(numeric_nominal, str_nominal)
      b = tuple_of(int_nominal, str_nominal)
      expect(accepts(a, b)).to be_yes
    end

    it "rejects Tuple of mismatched arity" do
      a = tuple_of(int_nominal, str_nominal)
      b = tuple_of(int_nominal)
      expect(accepts(a, b)).to be_no
    end

    it "rejects non-Tuple, non-Array values" do
      a = tuple_of(int_nominal)
      expect(accepts(a, int_nominal)).to be_no
      expect(accepts(a, Rigor::Type::Combinator.nominal_of(Hash, type_args: [int_nominal, int_nominal]))).to be_no
    end

    # Issue #2428 — an `Array[E]` has unknown arity, so a tuple answers `maybe` unless some position rejects
    # every member of `E`, which no length can repair.
    describe "against an Array of unknown arity" do
      def int_pair = tuple_of(int_nominal, int_nominal)
      def array_of(elem) = Rigor::Type::Combinator.nominal_of(Array, type_args: [elem])

      it "answers yes for a Tuple of matching arity and members" do
        expect(accepts(int_pair, tuple_of(int_constant, int_constant))).to be_yes
      end

      it "answers maybe for a raw Array, an Array[untyped] and an Array whose element every position holds" do
        expect(accepts(int_pair, Rigor::Type::Combinator.nominal_of(Array))).to be_maybe
        expect(accepts(int_pair, array_of(dyn_top))).to be_maybe
        expect(accepts(int_pair, array_of(Rigor::Type::Combinator.union(str_nominal, dyn_top)))).to be_maybe
        expect(accepts(int_pair, array_of(int_nominal))).to be_maybe
        expect(accepts(int_pair, array_of(int_or_str))).to be_maybe
      end

      it "answers maybe for a non-empty-array Difference" do
        non_empty = Rigor::Type::Combinator.non_empty_array(int_nominal)
        expect(accepts(int_pair, non_empty)).to be_maybe
      end

      it "answers no when a position rejects every element member" do
        expect(accepts(int_pair, array_of(Rigor::Type::Combinator.nominal_of(Symbol)))).to be_no
        expect(accepts(tuple_of(int_nominal, str_nominal), array_of(str_nominal))).to be_no
      end

      it "answers no for an Array subclass" do
        subclass = Class.new(Array)
        stub_const("RigorSpecArraySub", subclass)
        expect(accepts(int_pair, Rigor::Type::Combinator.nominal_of("RigorSpecArraySub"))).to be_no
      end

      it "reports the maybe as resting on the unread array, and nothing else as such" do
        expect(described_class.maybe_rests_on_unread_shape?(int_pair, array_of(int_nominal))).to be(true)
        expect(described_class.maybe_rests_on_unread_shape?(array_of(int_nominal), array_of(int_nominal)))
          .to be(false)
      end
    end

    it "Nominal[Array] accepts a Tuple via projection" do
      array_raw = Rigor::Type::Combinator.nominal_of(Array)
      tup = tuple_of(int_constant, str_constant)
      expect(accepts(array_raw, tup)).to be_yes
    end

    it "Nominal[Array, [union]] accepts Tuple element-wise via projection" do
      array_int = Rigor::Type::Combinator.nominal_of(Array, type_args: [int_nominal])
      tup = tuple_of(int_constant, Rigor::Type::Combinator.constant_of(2))
      expect(accepts(array_int, tup)).to be_yes
    end
  end

  describe "DataInstance acceptance (ADR-48 member instances)" do
    def data_instance(class_name = nil)
      Rigor::Type::Combinator.data_instance_of(
        members: { x: int_constant }, class_name: class_name
      )
    end

    it "Nominal of the tagging class accepts a DataInstance via projection" do
      point = Rigor::Type::Combinator.nominal_of("Point")
      expect(accepts(point, data_instance("Point"))).to be_yes
    end

    it "an optional declared return (Nominal | nil) accepts a DataInstance" do
      declared = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of("Point"),
        Rigor::Type::Combinator.constant_of(nil)
      )
      expect(accepts(declared, data_instance("Point"))).to be_yes
    end

    it "Nominal[Data] accepts the anonymous local-bound form via projection" do
      data_nominal = Rigor::Type::Combinator.nominal_of("Data")
      expect(accepts(data_nominal, data_instance)).to be_yes
    end
  end

  describe "BoundMethod acceptance (#4424)" do
    let(:bound) { Rigor::Type::Combinator.bound_method_of(Rigor::Type::Combinator.constant_of("x"), :upcase) }

    def nominal(name) = Rigor::Type::Combinator.nominal_of(name)

    it "is accepted where Method is" do
      optional = Rigor::Type::Combinator.union(nominal("Method"), Rigor::Type::Combinator.constant_of(nil))
      either = Rigor::Type::Combinator.union(nominal("Method"), nominal("Proc"))

      [nominal("Method"), nominal("Object"), optional, either].each do |declared|
        expect(accepts(declared, bound, mode: :declared)).to be_yes, declared.describe
      end
    end

    it "is not a Method to overload selection and the container readers, which ask `:gradual`" do
      expect(accepts(nominal("Method"), bound)).to be_no
    end

    it "is rejected where a Method is not admitted" do
      wrong = Rigor::Type::Combinator.union(nominal("Integer"), nominal("String"))

      expect(accepts(wrong, bound, mode: :declared)).to be_no
      expect(accepts(nominal("UnboundMethod"), bound, mode: :declared)).to be_no
      expect(accepts(nominal("Method"), nominal("UnboundMethod"))).to be_no
    end
  end

  # #4424: a carrier with no branch in `accepts_nominal` is rejected where its own class is declared. Every carrier
  # class under `Rigor::Type` is either sampled against that class, as a declared-type reader asks, or listed here.
  describe "every carrier against its own class" do
    it "samples or excuses every carrier class" do
      carriers = Rigor::Type.constants.map { |name| Rigor::Type.const_get(name) }
                            .select { |klass| klass.is_a?(Class) && klass.method_defined?(:erase_to_rbs) }

      listed = acceptance_carrier_samples.keys + ACCEPTANCE_CLASSLESS + ACCEPTANCE_KNOWN_EXCEPTIONS

      expect(listed).to match_array(carriers)
    end

    acceptance_carrier_samples.each do |carrier, (type, class_name)|
      it "Nominal[#{class_name}] does not reject a #{carrier.name.split('::').last}" do
        expect(accepts(Rigor::Type::Combinator.nominal_of(class_name), type, mode: :declared)).not_to be_no
      end
    end
  end

  describe "HashShape acceptance (Slice 5)" do
    def shape(pairs = nil, **options)
      if pairs.nil?
        pairs = options
        options = {}
      end
      Rigor::Type::Combinator.hash_shape_of(pairs, **options)
    end

    it "accepts a HashShape with the same keys and accepted values (depth covariant)" do
      a = shape(a: numeric_nominal)
      b = shape(a: int_nominal)
      expect(accepts(a, b)).to be_yes
    end

    it "rejects extra known keys when the target shape is closed" do
      a = shape(a: int_nominal)
      b = shape(a: int_nominal, b: str_nominal)
      expect(accepts(a, b)).to be_no
    end

    it "accepts extra known keys when the target shape is open" do
      a = shape({ a: int_nominal }, extra_keys: :open)
      b = shape(a: int_nominal, b: str_nominal)
      expect(accepts(a, b)).to be_yes
    end

    it "rejects a HashShape missing a required key" do
      a = shape(a: int_nominal, b: str_nominal)
      b = shape(a: int_nominal)
      expect(accepts(a, b)).to be_no
    end

    it "allows optional keys to be absent on the right" do
      a = shape({ a: int_nominal, b: str_nominal }, optional_keys: [:b])
      b = shape(a: int_nominal)
      expect(accepts(a, b)).to be_yes
    end

    it "rejects an optional source key for a required target key" do
      a = shape(a: int_nominal)
      b = shape({ a: int_nominal }, optional_keys: [:a])
      expect(accepts(a, b)).to be_no
    end

    # An open source may hold keys the analysis does not know, so a closed target cannot prove it exact; it may
    # equally hold only the known ones (`h = { a: 1 }; h.default = 0`, #1281). What the source does know still
    # rules the record out.
    it "cannot decide an open source whose known keys and values the closed target accepts" do
      a = shape(a: int_nominal)
      expect(accepts(a, shape({ a: int_nominal }, extra_keys: :open))).to be_maybe
      expect(accepts(shape({ a: int_nominal, b: str_nominal }, optional_keys: [:b]),
                     shape({ a: int_nominal }, extra_keys: :open))).to be_maybe
    end

    it "rejects an open source missing a required key, holding a known extra key, or with a refused value" do
      a = shape(a: int_nominal)
      expect(accepts(a, shape({}, extra_keys: :open))).to be_no
      expect(accepts(a, shape({ a: int_nominal, b: str_nominal }, extra_keys: :open))).to be_no
      expect(accepts(a, shape({ a: int_nominal, b: str_nominal }, extra_keys: :open, optional_keys: [:b]))).to be_no
      expect(accepts(a, shape({ a: str_nominal }, extra_keys: :open))).to be_no
    end

    it "rejects non-HashShape values" do
      a = shape(a: int_nominal)
      expect(accepts(a, str_nominal)).to be_no
    end

    it "rejects a Hash[K, V] whose type arguments carry no Dynamic arm" do
      a = shape(a: int_nominal)
      precise = Rigor::Type::Combinator.nominal_of(Hash,
                                                   type_args: [Rigor::Type::Combinator.nominal_of(Symbol), int_nominal])
      expect(accepts(a, precise)).to be_no
    end

    # A `Hash` nominal that carries a gradual arm, or no type arguments at all, says the analysis could not read
    # the entries — a hash literal's `**splat` adds that arm by design — so it cannot prove a record's keys either
    # way. `{ **BASE, b: 2 }` against `-> { a: Integer, b: Integer }` reported a mismatch on correct code.
    it "cannot decide a raw Hash or a Hash[K, V] carrying a Dynamic arm" do
      c = Rigor::Type::Combinator
      a = shape(a: int_nominal, b: int_nominal)
      splat_keys = c.union(c.constant_of(:a), c.constant_of(:b), dyn_top)
      splatted = c.nominal_of(Hash, type_args: [splat_keys, c.union(int_constant, c.constant_of(2), dyn_top)])
      untyped_values = c.nominal_of(Hash, type_args: [c.nominal_of(Symbol), dyn_top])

      expect(accepts(a, c.nominal_of(Hash))).to be_maybe
      expect(accepts(a, splatted)).to be_maybe
      expect(accepts(a, untyped_values)).to be_maybe
      expect(accepts(a, c.non_empty_hash(dyn_top, dyn_top))).to be_maybe
    end

    # The gradual arm excuses only what it covers: a precise `K` or `V` that rules the record out still does.
    it "rejects a gradual Hash whose precise key or value argument rules the record out" do
      c = Rigor::Type::Combinator
      a = shape(a: int_nominal)
      string_keys = c.nominal_of(Hash, type_args: [str_nominal, dyn_top])
      string_values = c.nominal_of(Hash, type_args: [dyn_top, str_nominal])
      mixed_values = c.nominal_of(Hash, type_args: [dyn_top, int_or_str])

      expect(accepts(a, string_keys)).to be_no
      expect(accepts(a, string_values)).to be_no
      expect(accepts(a, mixed_values)).to be_maybe
    end

    it "still rejects a Hash subclass carrying a Dynamic arm" do
      a = shape(a: int_nominal)
      subclass = Rigor::Type::Combinator.nominal_of("ActiveSupport::HashWithIndifferentAccess",
                                                    type_args: [dyn_top, dyn_top])
      expect(accepts(a, subclass)).to be_no
    end

    it "Nominal[Hash] accepts a HashShape via projection" do
      hash_raw = Rigor::Type::Combinator.nominal_of(Hash)
      sh = shape(a: int_constant, b: str_constant)
      expect(accepts(hash_raw, sh)).to be_yes
    end

    it "Nominal[Hash, [Symbol, Integer]] accepts HashShape with symbol keys and integer values" do
      hash_int = Rigor::Type::Combinator.nominal_of(
        Hash,
        type_args: [Rigor::Type::Combinator.nominal_of(Symbol), int_nominal]
      )
      sh = shape(a: int_constant, b: Rigor::Type::Combinator.constant_of(2))
      expect(accepts(hash_int, sh)).to be_yes
    end
  end

  describe "Difference acceptance (survivor #5 self-mutation adjudication)" do
    def diff(base, removed_val)
      Rigor::Type::Combinator.difference(base, removed_val)
    end

    it "accepts a Difference whose base accepts and removed matches" do
      non_empty = Rigor::Type::Combinator.non_empty_string
      other_non_empty = diff(str_nominal, Rigor::Type::Combinator.constant_of(""))
      expect(accepts(non_empty, other_non_empty)).to be_yes
    end

    it "rejects a Difference whose removed values differ" do
      non_empty = Rigor::Type::Combinator.non_empty_string
      other_diff = diff(str_nominal, Rigor::Type::Combinator.constant_of("x"))
      expect(accepts(non_empty, other_diff)).to be_no
    end

    it "rejects a non-Difference value when self is Difference" do
      non_empty = Rigor::Type::Combinator.non_empty_string
      expect(accepts(non_empty, str_nominal)).to be_no
    end

    it "rejects when base does not accept" do
      non_empty = Rigor::Type::Combinator.non_empty_string
      other = diff(int_nominal, Rigor::Type::Combinator.constant_of(""))
      expect(accepts(non_empty, other)).to be_no
    end
  end

  # Issues #680, #689. `HostClasses.resolve` resolves a class name taken from the ANALYSED PROGRAM without triggering
  # `const_missing` or executing pending autoloads inside the analyzer.
  describe "resolving class names safely (#680, #689)" do
    describe "guarding against pending autoloads (#689)" do
      let(:autoload_dir) { Dir.mktmpdir("rigor-spec-autoload-") }
      let(:marker_path)  { File.join(autoload_dir, "fired.marker") }
      let(:target_path)  { File.join(autoload_dir, "probe_target.rb") }
      let(:probe) do
        File.write(target_path, <<~RUBY)
          File.write(#{marker_path.dump}, "fired")
          class RigorSpecAutoloadProbe
            class Target; end
          end
        RUBY
        Module.new.tap { |mod| mod.autoload(:Target, target_path) }
      end

      after { FileUtils.remove_entry(autoload_dir) if File.directory?(autoload_dir) }

      it "returns nil without firing a pending autoload" do
        stub_const("RigorSpecAutoloadProbe", probe)

        resolved = Rigor::Inference::HostClasses.resolve("RigorSpecAutoloadProbe::Target")
        expect(resolved).to be_nil
        expect(File.exist?(marker_path)).to be(false)
        expect(probe.autoload?(:Target)).to eq(target_path)
      end

      it "declines when accepting a nominal of an autoload-registered class without firing the autoload" do
        stub_const("RigorSpecAutoloadProbe", probe)
        nominal = Rigor::Type::Combinator.nominal_of("RigorSpecAutoloadProbe::Target")

        expect(accepts(nominal, int_constant)).to be_no
        expect(File.exist?(marker_path)).to be(false)
        expect(probe.autoload?(:Target)).to eq(target_path)
      end

      it "resolves a class that was already genuinely loaded" do
        expect(Rigor::Inference::HostClasses.resolve("String")).to eq(String)
        expect(Rigor::Inference::HostClasses.resolve("Process::Status")).to eq(Process::Status)
      end

      it "returns nil for non-module constants, unknown constants, and malformed names" do
        expect(Rigor::Inference::HostClasses.resolve("File::SEPARATOR")).to be_nil
        expect(Rigor::Inference::HostClasses.resolve("RigorSpecNonExistentConstant")).to be_nil
        expect(Rigor::Inference::HostClasses.resolve("")).to be_nil
        expect(Rigor::Inference::HostClasses.resolve("::")).to be_nil
        expect(Rigor::Inference::HostClasses.resolve(nil)).to be_nil
      end
    end

    describe "widening rescue to catch throwing resolution (#680)" do
      def exploding_nominal_via_const_defined(exception)
        probe = Module.new do
          define_singleton_method(:const_defined?) { |*| raise exception }
        end
        stub_const("RigorSpecThrowingProbe", probe)
        Rigor::Type::Combinator.nominal_of("RigorSpecThrowingProbe::BOOM")
      end

      def exploding_nominal_via_const_missing(exception)
        probe = Module.new do
          define_singleton_method(:const_missing) { |_name| raise exception }
        end
        stub_const("RigorSpecThrowingProbe", probe)
        Rigor::Type::Combinator.nominal_of("RigorSpecThrowingProbe::BOOM")
      end

      it "answers instead of killing the process when the resolution raises SystemExit" do
        # `prism/translation/ruby_parser.rb` calls `exit` at the top level when `sexp_processor` is absent, and
        # `SystemExit` is not a `StandardError` — the old `rescue NameError` let it past every rescue in the analysis
        # path, so `rigor check` died with no diagnostics and no summary.
        nominal = exploding_nominal_via_const_defined(SystemExit.new(3))

        expect { accepts(nominal, int_constant) }.not_to raise_error
        expect(accepts(nominal, int_constant)).to be_no
      end

      it "answers instead of propagating when the resolution raises a ScriptError" do
        nominal = exploding_nominal_via_const_defined(LoadError.new("library not found"))

        expect(accepts(nominal, int_constant)).to be_no
      end

      it "returns no when constant is undefined on a probe defining const_missing" do
        nominal = exploding_nominal_via_const_missing(RuntimeError.new("should not be called"))

        expect(accepts(nominal, int_constant)).to be_no
      end

      it "leaves a class that resolves normally at the verdict it already had (the widening moves nothing)" do
        expect(accepts(int_nominal, int_constant)).to be_yes
        expect(accepts(str_nominal, int_constant)).to be_no
        expect(accepts(numeric_nominal, int_constant)).to be_yes
      end
    end

    describe "analysing a reference to an autoload-registered class", type: :runner do
      let(:autoload_dir) { Dir.mktmpdir("rigor-spec-autoload-run-") }
      let(:marker_path)  { File.join(autoload_dir, "fired.marker") }
      let(:target_path)  { File.join(autoload_dir, "probe_target.rb") }
      let(:probe) do
        File.write(target_path, <<~RUBY)
          File.write(#{marker_path.dump}, "fired")
          class RigorSpecAutoloadRunProbe
            class Target; end
          end
        RUBY
        Module.new.tap { |mod| mod.autoload(:Target, target_path) }
      end

      after { FileUtils.remove_entry(autoload_dir) if File.directory?(autoload_dir) }

      it "completes analysis and leaves the autoload pending" do
        stub_const("RigorSpecAutoloadRunProbe", probe)
        analyze(<<~RUBY)
          class RigorSpecAutoloadRunProbe
            class Target; end
          end
          1 + RigorSpecAutoloadRunProbe::Target.new
        RUBY

        expect(File.exist?(marker_path)).to be(false)
        expect(probe.autoload?(:Target)).to eq(target_path)
      end
    end
  end

  describe "StructClass and DataClass as Class subtypes (#634)" do
    let(:struct_class) { Rigor::Type::Combinator.struct_class_of(members: %i[text]) }
    let(:data_class) { Rigor::Type::Combinator.data_class_of(members: %i[text]) }

    it "accepts StructClass and DataClass under meta nominals (Class, Module, Object, Kernel, BasicObject)" do
      %w[Class Module Object Kernel BasicObject].each do |name|
        target = Rigor::Type::Combinator.nominal_of(name)
        expect(accepts(target, struct_class)).to be_yes
        expect(accepts(target, data_class)).to be_yes
      end
    end

    it "rejects StructClass and DataClass under non-meta nominals (String, Struct, Data)" do
      %w[String Struct Data].each do |name|
        target = Rigor::Type::Combinator.nominal_of(name)
        expect(accepts(target, struct_class)).to be_no
        expect(accepts(target, data_class)).to be_no
      end
    end

    it "checks the instance type carried by Class[T]" do
      string_class = Rigor::Type::Combinator.nominal_of("Class", type_args: [str_nominal])
      struct_meta = Rigor::Type::Combinator.nominal_of(
        "Class", type_args: [Rigor::Type::Combinator.nominal_of("Struct")]
      )
      data_meta = Rigor::Type::Combinator.nominal_of(
        "Class", type_args: [Rigor::Type::Combinator.nominal_of("Data")]
      )

      expect(accepts(string_class, struct_class)).to be_no
      expect(accepts(string_class, data_class)).to be_no
      expect(accepts(struct_meta, struct_class)).to be_yes
      expect(accepts(struct_meta, data_class)).to be_no
      expect(accepts(data_meta, struct_class)).to be_no
      expect(accepts(data_meta, data_class)).to be_yes
    end

    it "accepts StructClass under Singleton[Struct] and DataClass under Singleton[Data]" do
      expect(accepts(Rigor::Type::Combinator.singleton_of("Struct"), struct_class)).to be_yes
      expect(accepts(Rigor::Type::Combinator.singleton_of("Data"), data_class)).to be_yes
      expect(accepts(Rigor::Type::Combinator.singleton_of("Object"), struct_class)).to be_yes
      expect(accepts(Rigor::Type::Combinator.singleton_of("Object"), data_class)).to be_yes
    end

    it "rejects StructClass and DataClass under unrelated Singletons" do
      expect(accepts(Rigor::Type::Combinator.singleton_of("String"), struct_class)).to be_no
      expect(accepts(Rigor::Type::Combinator.singleton_of("String"), data_class)).to be_no
      expect(accepts(Rigor::Type::Combinator.singleton_of("Struct"), data_class)).to be_no
      expect(accepts(Rigor::Type::Combinator.singleton_of("Data"), struct_class)).to be_no
    end

    it "uses the factory ancestry rather than an unresolved assigned name for Singleton acceptance" do
      named_struct = Rigor::Type::Combinator.struct_class_of(members: %i[text], class_name: "Point")
      named_data = Rigor::Type::Combinator.data_class_of(members: %i[text], class_name: "Value")

      expect(accepts(Rigor::Type::Combinator.singleton_of("Struct"), named_struct)).to be_yes
      expect(accepts(Rigor::Type::Combinator.singleton_of("Data"), named_data)).to be_yes
      expect(accepts(Rigor::Type::Combinator.singleton_of("String"), named_struct)).to be_no
      expect(accepts(Rigor::Type::Combinator.singleton_of("String"), named_data)).to be_no
    end
  end

  describe "Type#accepts public surface" do
    it "every type form exposes accepts as a public method" do
      [top, bot, dyn_top, int_nominal, int_singleton, int_constant, int_or_str].each do |t|
        expect(t).to respond_to(:accepts)
        result = t.accepts(int_constant)
        expect(result).to be_a(Rigor::Type::AcceptsResult)
      end
    end

    it "delegates to Acceptance.accepts with the same mode" do
      result = int_nominal.accepts(int_constant)
      expect(result).to be_yes
      expect(result.mode).to eq(:gradual)
    end
  end
end
