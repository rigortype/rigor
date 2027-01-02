# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Inference::MethodDispatcher::KernelDispatch do
  def receiver = Rigor::Type::Combinator.nominal_of("Object")
  def nominal(name) = Rigor::Type::Combinator.nominal_of(name)
  def constant_of(value) = Rigor::Type::Combinator.constant_of(value)
  def array_of(*type_args) = Rigor::Type::Combinator.nominal_of("Array", type_args: type_args)
  def tuple_of(*elements) = Rigor::Type::Combinator.tuple_of(*elements)
  def union_of(*members) = Rigor::Type::Combinator.union(*members)

  def dispatch(arg, **rest)
    described_class.try_dispatch(cc(receiver: receiver, method_name: :Array, args: [arg], **rest))
  end

  describe ".try_dispatch on Kernel#Array" do
    it "wraps a Nominal scalar as Array[Nominal]" do
      expect(dispatch(nominal("Integer"))).to eq(array_of(nominal("Integer")))
    end

    it "preserves the element type when the argument is already Array[E]" do
      expect(dispatch(array_of(nominal("String")))).to eq(array_of(nominal("String")))
    end

    it "treats Constant[nil] as the empty Array (element Bot)" do
      expect(dispatch(constant_of(nil))).to eq(array_of(Rigor::Type::Combinator.bot))
    end

    it "materialises a Tuple as Array[union of elements]" do
      tuple = tuple_of(nominal("Integer"), nominal("String"))
      expect(dispatch(tuple)).to eq(array_of(union_of(nominal("Integer"), nominal("String"))))
    end

    it "distributes across a Union by mapping element_type_of over each member" do
      union = union_of(nominal("Target"), array_of(nominal("Target")))
      expect(dispatch(union)).to eq(array_of(nominal("Target")))
    end

    it "keeps the constant-string element shape (Array(\"x\") -> [\"x\"])" do
      expect(dispatch(constant_of("x"))).to eq(array_of(constant_of("x")))
    end

    it "returns nil for shapes the tier cannot prove (Dynamic, Top, Bot)" do
      expect(dispatch(Rigor::Type::Combinator.untyped)).to be_nil
      expect(dispatch(Rigor::Type::Combinator.top)).to be_nil
      expect(dispatch(Rigor::Type::Combinator.bot)).to be_nil
    end

    it "keeps a Dynamic's static part gradual, and answers no empty Array for Dynamic[nil]" do
      dynamic = ->(facet) { Rigor::Type::Combinator.dynamic(facet) }
      expect(dispatch(dynamic.call(array_of(nominal("String"))))).to eq(array_of(dynamic.call(nominal("String"))))
      expect(dispatch(dynamic.call(nominal("String")))).to eq(array_of(dynamic.call(nominal("String"))))
      expect(dispatch(dynamic.call(constant_of(nil)))).to eq(array_of(Rigor::Type::Combinator.untyped))
    end

    it "gives a union member it cannot prove an unknown element" do
      union = union_of(nominal("Integer"), Rigor::Type::Combinator.untyped)
      expect(dispatch(union)).to eq(array_of(union))
    end

    # A Hash literal may have grown since, so its pairs take the mutation floor (#4544).
    def grown_pair
      parts = [nominal("Symbol"), nominal("Integer")]
      tuple_of(*parts.map { |part| union_of(part, Rigor::Type::Combinator.untyped) })
    end

    it "converts a Hash shape through to_a, keeping the pair" do
      shape = Rigor::Type::Combinator.hash_shape_of({ a: constant_of(1) })
      expect(dispatch(shape)).to eq(array_of(grown_pair))
      expect(dispatch(Rigor::Type::Combinator.hash_shape_of({}))).to eq(array_of(Rigor::Type::Combinator.untyped))
    end

    it "converts a Hash shape narrowed to non-empty through to_a too" do
      shape = Rigor::Type::Combinator.hash_shape_of({ a: constant_of(1) })
      narrowed = Rigor::Type::Combinator.difference(shape, Rigor::Type::Combinator.hash_shape_of({}))
      context = cc(receiver: receiver, method_name: :Array, args: [narrowed], environment: Rigor::Environment.default)
      expect(described_class.try_dispatch(context)).to eq(array_of(grown_pair))
    end

    it "widens every half of a narrowed Hash shape, a class among them" do
      shape = Rigor::Type::Combinator.hash_shape_of({ a: nominal("Integer") })
      narrowed = Rigor::Type::Combinator.difference(shape, Rigor::Type::Combinator.hash_shape_of({}))
      expect(dispatch(narrowed, environment: Rigor::Environment.default)).to eq(array_of(grown_pair))
    end

    it "converts a Range and a Set without a scope, as RBS declares their to_a" do
      set = Rigor::Type::Combinator.nominal_of("Set", type_args: [nominal("Symbol")])
      environment = Rigor::Environment.default
      expect(dispatch(constant_of(1..2), environment: environment)).to eq(tuple_of(constant_of(1), constant_of(2)))
      expect(dispatch(set, environment: environment)).to eq(array_of(nominal("Symbol")))
    end

    it "declines methods other than :Array (Integer with non-refined arg falls through to RBS)" do
      result = described_class.try_dispatch(cc(receiver: receiver, method_name: :Integer, args: [nominal("String")]))
      expect(result).to be_nil
    end

    it "declines arities other than 1" do
      two_args = [nominal("String"), nominal("Integer")]
      expect(described_class.try_dispatch(cc(receiver: receiver, method_name: :Array, args: []))).to be_nil
      expect(described_class.try_dispatch(cc(receiver: receiver, method_name: :Array, args: two_args))).to be_nil
    end
  end

  describe ".try_dispatch on Kernel#Integer (v0.1.1 Track 1 slice 2b)" do
    def universal_int = Rigor::Type::Combinator.universal_int

    def integer_dispatch(arg)
      described_class.try_dispatch(cc(receiver: receiver, method_name: :Integer, args: [arg]))
    end

    it "narrows Integer(decimal-int-string) to universal-int (signed: `\"-7\"` parses to -7)" do
      # The decimal-int-string predicate `/\A-?\d+\z/` admits a leading sign, so `Integer("-7") == -7 < 0` — the result
      # is a plain Integer, NOT non-negative-int. `Integer()` is total over the carrier, so the (signed) IntegerRange is
      # sound.
      expect(integer_dispatch(Rigor::Type::Combinator.decimal_int_string)).to eq(universal_int)
    end

    it "declines Integer(numeric-string) — the widened grammar is not Integer-total nor non-negative" do
      # numeric-string now covers the full Ruby numeric-literal grammar (`1.5`, `2i`, `-3`, …), so
      # Integer(numeric_string) may raise or be negative — narrowing it to non-negative-int would be unsound.
      expect(integer_dispatch(Rigor::Type::Combinator.numeric_string)).to be_nil
    end

    it "declines on non-digit refinements (lowercase / uppercase / hex)" do
      [
        Rigor::Type::Combinator.lowercase_string,
        Rigor::Type::Combinator.uppercase_string,
        Rigor::Type::Combinator.hex_int_string,
        Rigor::Type::Combinator.octal_int_string
      ].each do |arg|
        expect(integer_dispatch(arg)).to be_nil
      end
    end

    it "declines on plain Nominal[String] (no predicate to lean on)" do
      expect(integer_dispatch(nominal("String"))).to be_nil
    end

    it "declines on `Integer(refined-string, base)` (refinement path is no-base only)" do
      result = described_class.try_dispatch(cc(
                                              receiver: receiver,
                                              method_name: :Integer,
                                              args: [Rigor::Type::Combinator.decimal_int_string, constant_of(10)]
                                            ))
      expect(result).to be_nil
    end
  end

  describe ".try_dispatch on Kernel#Integer / Kernel#Float (constant folding)" do
    def kernel_dispatch(method_name, *args)
      described_class.try_dispatch(cc(receiver: receiver, method_name: method_name, args: args))
    end

    it "folds Integer() on a constant string" do
      expect(kernel_dispatch(:Integer, constant_of("42"))).to eq(constant_of(42))
      expect(kernel_dispatch(:Integer, constant_of("  -7  "))).to eq(constant_of(-7))
    end

    it "folds Integer() with an explicit base" do
      expect(kernel_dispatch(:Integer, constant_of("ff"), constant_of(16))).to eq(constant_of(255))
    end

    it "folds Integer() on a constant numeric (truncating a Float)" do
      expect(kernel_dispatch(:Integer, constant_of(3.7))).to eq(constant_of(3))
    end

    it "declines Integer() on an unparseable string" do
      expect(kernel_dispatch(:Integer, constant_of("not a number"))).to be_nil
    end

    # #4210 — these raise `RangeError`, which discarded every diagnostic of the file.
    it "declines Integer() and Float() on a constant Ruby raises RangeError for" do
      expect(kernel_dispatch(:Integer, constant_of(Complex(3, 2)))).to be_nil
      expect(kernel_dispatch(:Integer, constant_of(Float::INFINITY))).to be_nil
      expect(kernel_dispatch(:Float, constant_of(Complex(3, 2)))).to be_nil
      expect(kernel_dispatch(:Integer, constant_of(Complex(3, 0)))).to eq(constant_of(3))
    end

    it "declines Integer() on a non-string / non-numeric constant" do
      expect(kernel_dispatch(:Integer, constant_of(nil))).to be_nil
    end

    it "folds Float() on a constant string or numeric" do
      expect(kernel_dispatch(:Float, constant_of("3.14"))).to eq(constant_of(3.14))
      expect(kernel_dispatch(:Float, constant_of(42))).to eq(constant_of(42.0))
    end

    it "declines Float() on an unparseable string" do
      expect(kernel_dispatch(:Float, constant_of("abc"))).to be_nil
    end
  end

  describe ".try_dispatch on Kernel#p / Kernel#pp (identity typing)" do
    def printer_dispatch(method_name, *args)
      described_class.try_dispatch(cc(receiver: receiver, method_name: method_name, args: args))
    end

    it "passes a single argument's type through verbatim (Constant)" do
      expect(printer_dispatch(:p, constant_of(1))).to eq(constant_of(1))
      expect(printer_dispatch(:pp, constant_of(:sym))).to eq(constant_of(:sym))
    end

    it "preserves shape carriers unchanged (HashShape / Tuple)" do
      shape = Rigor::Type::Combinator.hash_shape_of(a: constant_of(1))
      expect(printer_dispatch(:p, shape)).to equal(shape)
      tuple = tuple_of(constant_of(1), constant_of(2))
      expect(printer_dispatch(:pp, tuple)).to equal(tuple)
    end

    it "passes Dynamic through unchanged — Dynamic in, Dynamic out, never concretized" do
      dynamic = Rigor::Type::Combinator.untyped
      expect(printer_dispatch(:p, dynamic)).to equal(dynamic)
    end

    it "returns a Tuple of the argument types for the n-arg form" do
      expect(printer_dispatch(:p, constant_of(1), constant_of(2)))
        .to eq(tuple_of(constant_of(1), constant_of(2)))
    end

    it "declines the zero-arg form (RBS nil is already exact)" do
      expect(printer_dispatch(:p)).to be_nil
      expect(printer_dispatch(:pp)).to be_nil
    end
  end

  describe ".try_dispatch on Kernel#String" do
    def string_dispatch(*args)
      described_class.try_dispatch(cc(receiver: receiver, method_name: :String, args: args))
    end

    it "folds value-pinned scalar constants to Constant[String]" do
      expect(string_dispatch(constant_of(42))).to eq(constant_of("42"))
      expect(string_dispatch(constant_of(:sym))).to eq(constant_of("sym"))
      expect(string_dispatch(constant_of(1.5))).to eq(constant_of("1.5"))
      expect(string_dispatch(constant_of(nil))).to eq(constant_of(""))
      expect(string_dispatch(constant_of(true))).to eq(constant_of("true"))
      expect(string_dispatch(constant_of("already"))).to eq(constant_of("already"))
    end

    it "declines non-constant and non-safe-class arguments" do
      expect(string_dispatch(nominal("Integer"))).to be_nil
      expect(string_dispatch(Rigor::Type::Combinator.untyped)).to be_nil
    end

    it "declines arities other than 1" do
      expect(string_dispatch).to be_nil
      expect(string_dispatch(constant_of(1), constant_of(2))).to be_nil
    end
  end

  describe ".try_dispatch on Kernel#Hash (trivially-sound slice)" do
    def hash_dispatch(*args)
      described_class.try_dispatch(cc(receiver: receiver, method_name: :Hash, args: args))
    end

    it "passes a HashShape argument through unchanged" do
      shape = Rigor::Type::Combinator.hash_shape_of(a: constant_of(1))
      expect(hash_dispatch(shape)).to equal(shape)
    end

    it "collapses Hash(nil) and Hash(empty Tuple) to the empty HashShape" do
      empty = Rigor::Type::Combinator.hash_shape_of({})
      expect(hash_dispatch(constant_of(nil))).to eq(empty)
      expect(hash_dispatch(tuple_of)).to eq(empty)
    end

    it "declines everything else (to_hash protocol not decidable from types)" do
      expect(hash_dispatch(constant_of(1))).to be_nil
      expect(hash_dispatch(tuple_of(constant_of(1)))).to be_nil
      expect(hash_dispatch(nominal("Hash"))).to be_nil
      expect(hash_dispatch).to be_nil
    end
  end

  describe ".try_dispatch on Kernel#Rational / #Complex" do
    def numeric_kernel(method_name, *args)
      described_class.try_dispatch(
        cc(receiver: receiver, method_name: method_name, args: args.map { |a| constant_of(a) })
      )
    end

    it "folds Rational(num, den) with Ruby normalisation (2/4 -> 1/2)" do
      expect(numeric_kernel(:Rational, 2, 4).value).to eq(Rational(1, 2))
    end

    it "folds Complex(re, im) and the single-arg form" do
      expect(numeric_kernel(:Complex, 1, 2).value).to eq(Complex(1, 2))
      expect(numeric_kernel(:Complex, 3).value).to eq(Complex(3))
    end

    it "accepts Float / Rational / Complex constant args, not only Integer" do
      # Exercises each arm of numeric_constant?'s value-class `||` chain;
      # the Integer args above short-circuit before reaching them.
      expect(numeric_kernel(:Complex, 1.5, 2.5).value).to eq(Complex(1.5, 2.5))
      expect(numeric_kernel(:Complex, Rational(1, 2), Rational(3, 4)).value)
        .to eq(Complex(Rational(1, 2), Rational(3, 4)))
      expect(numeric_kernel(:Complex, Complex(1, 2)).value).to eq(Complex(1, 2))
    end

    it "declines when an argument is not a numeric Constant" do
      expect(numeric_kernel(:Rational, "x")).to be_nil
    end

    it "declines arities other than 1 or 2" do
      expect(numeric_kernel(:Rational, 1, 2, 3)).to be_nil
    end
  end

  # ADR-91 WD2 — the `Kernel#format` / `Kernel#sprintf` template fold moved here from
  # LiteralStringFolding. These probes call `try_dispatch` directly, so they vouch for ownership
  # (the dispatcher's WD1 gate is bypassed at this unit level); the fold body carries no ownership
  # check of its own any more.
  describe ".try_dispatch on Kernel#format / Kernel#sprintf (ADR-91 WD2)" do
    let(:literal_string) { Rigor::Type::Combinator.literal_string }
    let(:string_const) { constant_of("hi") }
    let(:int_const) { constant_of(3) }
    let(:nominal_string) { nominal("String") }
    let(:nominal_integer) { nominal("Integer") }

    def fmt(method_name, *args)
      described_class.try_dispatch(cc(receiver: receiver, method_name: method_name, args: args))
    end

    it "lifts format(literal-string, literal-string) to literal-string" do
      expect(fmt(:format, string_const, literal_string)).to eq(literal_string)
    end

    it "lifts sprintf(literal-string template, Constant<Integer>) to literal-string" do
      expect(fmt(:sprintf, literal_string, int_const)).to eq(literal_string)
    end

    it "folds format(Constant template, Constant args) to the exact Constant[String]" do
      expect(fmt(:format, constant_of("%d"), int_const)).to eq(constant_of("3"))
    end

    it "folds sprintf(Constant template, Constant args) with width directives" do
      expect(fmt(:sprintf, constant_of("%05d"), constant_of(42))).to eq(constant_of("00042"))
    end

    it "declines the exact fold to the literal-string lift when a directive mismatches its argument" do
      expect(fmt(:format, constant_of("%d"), constant_of("abc"))).to eq(literal_string)
    end

    it "declines the exact fold when the result exceeds STRING_FOLD_BYTE_LIMIT" do
      limit = Rigor::Inference::MethodDispatcher::ConstantFolding::STRING_FOLD_BYTE_LIMIT
      expect(fmt(:format, constant_of("%#{limit + 1}d"), int_const)).to eq(literal_string)
    end

    # #2125 — the width is read from the template before `format` runs: two billion bytes took 13 s and 4 GB.
    it "declines a width past STRING_FOLD_BYTE_LIMIT without building the string" do
      allow(described_class).to receive(:format).and_call_original
      expect(fmt(:format, constant_of("%0200000000d"), int_const)).to eq(literal_string)
      expect(fmt(:sprintf, constant_of("%.5000f"), constant_of(1.0))).to eq(literal_string)
      expect(fmt(:format, constant_of("%*d"), constant_of(2e8), int_const)).to eq(literal_string)
      expect(fmt(:format, constant_of("%*d"), constant_of(Complex(200_000_000, 0)), int_const)).to eq(literal_string)
      expect(described_class).not_to have_received(:format)
    end

    it "declines when the template is not literal-bearing" do
      expect(fmt(:format, nominal_string, literal_string)).to be_nil
    end

    it "declines when a value arg is plain Nominal[Integer]" do
      expect(fmt(:format, string_const, nominal_integer)).to be_nil
    end

    it "declines an empty argument list" do
      expect(fmt(:format)).to be_nil
    end
  end

  describe "Kernel#rand (ADR-109 / #833)" do
    def receiver = Rigor::Type::Combinator.nominal_of("Object")
    def c(value) = Rigor::Type::Combinator.constant_of(value)

    def float_range(min, max, exclude_end: false)
      Rigor::Type::Combinator.float_range(min, max, exclude_end: exclude_end)
    end

    def integer_range(min, max) = Rigor::Type::Combinator.integer_range(min, max)

    def rand_fold(*arg_types)
      described_class.try_dispatch(cc(receiver: receiver, method_name: :rand, args: arg_types))
    end

    it "folds a literal range and declines an empty or unbounded one (nil / Errno::EDOM at run time)" do
      expect(rand_fold(c(1..6))).to eq(integer_range(1, 6))
      expect(rand_fold(c(0.0...1.0))).to eq(float_range(0.0, 1.0, exclude_end: true))
      expect(rand_fold(c(5..1))).to be_nil
      expect(rand_fold(c(1..))).to be_nil
    end

    it "leaves the bare, Integer-max and Float-max forms to the RBS tier" do
      expect(rand_fold).to be_nil
      expect(rand_fold(c(6))).to be_nil
      expect(rand_fold(c(1.5))).to be_nil
      expect(rand_fold(Rigor::Type::Combinator.nominal_of("Integer"))).to be_nil
      expect(rand_fold(c(1..6), c(2..3))).to be_nil
    end
  end
end
