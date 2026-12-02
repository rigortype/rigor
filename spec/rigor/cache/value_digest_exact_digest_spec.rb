# frozen_string_literal: true

require "spec_helper"
require "date"
require "rigor/cache/value_digest"

# The types the `.exact_digest` property below is taken over, as recipes: each builds its type afresh, so no two
# compared objects are the same object. `scalars` are the values a `Constant` pins; `recipes` are every carrier
# class defined under `Rigor::Type` (at any depth), bare and inside each kind of container. A carrier class defined
# anywhere else, a plugin's included, has no recipe here and nothing below speaks for it.
module ExactDigestTypeRecipes
  module_function

  # Every class under `Rigor::Type`, however deeply nested, that defines `describe`: the carriers the guards cover.
  def carrier_classes(namespace = Rigor::Type, seen = {}.compare_by_identity)
    return [] if seen[namespace]

    seen[namespace] = true
    namespace.constants(false).flat_map do |name|
      const = namespace.const_get(name, false)
      next [] unless const.is_a?(Module)

      (const.is_a?(Class) && const.method_defined?(:describe) ? [const] : []) + carrier_classes(const, seen)
    end
  end

  def scalars
    @scalars ||= build.first
  end

  def recipes
    @recipes ||= build.last
  end

  def build # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
    t = Rigor::Type

    # Values a `Constant` pins, each different from every other to some Ruby program. The comment names what tells a
    # look-alike pair apart where `==` does not.
    scalars = {
      "1" => -> { 1 },
      "1.0" => -> { 1.0 },
      "0.0" => -> { 0.0 },
      "-0.0" => -> { -0.0 }, # 1.0 / x
      "0" => -> { 0 },
      "NaN" => -> { Float::NAN },
      "Infinity" => -> { Float::INFINITY },
      "2**70" => -> { 2**70 },
      '"a"' => -> { +"a" },
      '"a".b' => -> { "a".b }, # x.encoding
      '"a" US-ASCII' => -> { "a".encode(Encoding::US_ASCII) },
      '"\xFF"' => -> { +"\xFF" },
      '"\xFF".b' => -> { "\xFF".b }, # x.valid_encoding?
      '""' => -> { +"" },
      '"1"' => -> { +"1" },
      '"é"' => -> { +"é" },
      '"é".b' => -> { "é".b },
      ":a" => -> { :a },
      ":b" => -> { :b },
      ':"1"' => -> { :"1" },
      "1..2" => -> { 1..2 },
      "1...2" => -> { 1...2 },
      "1.0..2.0" => -> { 1.0..2.0 }, # x.begin.class
      "1.." => -> { 1.. },
      "..2" => -> { ..2 },
      '"a".."b"' => -> { "a".."b" },
      "1/2r" => -> { Rational(1, 2) },
      "1/3r" => -> { Rational(1, 3) },
      "Complex(1, 0)" => -> { Complex(1, 0) },
      "Complex(1.0, 0)" => -> { Complex(1.0, 0) }, # x.real.class
      "Complex(0.0, 0)" => -> { Complex(0.0, 0) },
      "Complex(-0.0, 0)" => -> { Complex(-0.0, 0) },
      "/a/" => -> { Regexp.new("a") },
      "/a/n" => -> { Regexp.new("a", Regexp::NOENCODING) }, # x.options
      "/a/i" => -> { Regexp.new("a", Regexp::IGNORECASE) },
      "/b/" => -> { Regexp.new("b") },
      "/é/" => -> { Regexp.new("é") },
      "/a/u" => -> { Regexp.new("a".encode(Encoding::UTF_8), Regexp::FIXEDENCODING) }, # x.encoding
      "/a/ in EUC-JP" => -> { Regexp.new("a".encode(Encoding::EUC_JP), Regexp::FIXEDENCODING) },
      'Pathname("a")' => -> { Pathname("a") },
      'Pathname("b")' => -> { Pathname("b") },
      'Pathname("a".b)' => -> { Pathname("a".b) }, # x.to_s.encoding
      "Set[1]" => -> { Set[1] },
      "Set[1.0]" => -> { Set[1.0] },
      "Set[1, 2]" => -> { Set[1, 2] },
      "Set[2, 1]" => -> { Set[2, 1] }, # x.first
      'Set["a"]' => -> { Set["a"] },
      'Set["a".b]' => -> { Set["a".b] }, # x.first.encoding
      "Set[]" => -> { Set[] },
      "Date 2020-01-01" => -> { Date.new(2020, 1, 1) },
      "Date 2020-01-02" => -> { Date.new(2020, 1, 2) },
      "Date 2020-01-01 (English reform)" => -> { Date.new(2020, 1, 1, Date::ENGLAND) }, # x.start
      "DateTime 2020-01-01" => -> { DateTime.new(2020, 1, 1) },
      "Time 2020-01-01 UTC" => -> { Time.utc(2020, 1, 1) },
      "Time 2020-01-01 +09:00, the same instant" => -> { Time.new(2020, 1, 1, 9, 0, 0, "+09:00") }, # x.hour
      "Time 2020-01-01 +00:00, not UTC" => -> { Time.new(2020, 1, 1, 0, 0, 0, "+00:00") }, # x.utc?
      "Time 2020-01-02 UTC" => -> { Time.utc(2020, 1, 2) },
      "true" => -> { true },
      "false" => -> { false },
      "nil" => -> {}
    }

    int = -> { t::Nominal.new("Integer") }
    str = -> { t::Nominal.new("String") }
    one = -> { t::Constant.new(1) }

    # One recipe per way a carrier can differ, every field of every carrier varied at least once.
    carriers = {
      "top" => -> { t::Top.instance },
      "bot" => -> { t::Bot.instance },
      "untyped" => -> { t::Dynamic.new(t::Top.instance) },
      "Dynamic[Integer]" => -> { t::Dynamic.new(int.call) },
      "Integer" => int,
      "String" => str,
      "Array" => -> { t::Nominal.new("Array") },
      "Array[Integer]" => -> { t::Nominal.new("Array", [int.call]) },
      "Array[String]" => -> { t::Nominal.new("Array", [str.call]) },
      "Hash[Integer, String]" => -> { t::Nominal.new("Hash", [int.call, str.call]) },
      "Hash[String, Integer]" => -> { t::Nominal.new("Hash", [str.call, int.call]) },
      # #319 — two anonymous classes differ only in the position their name embeds, which `describe` drops.
      "#<Class> at a.rb:1" => -> { t::Nominal.new(t::AnonymousClassName.build("Class", "a.rb:1:1")) },
      "#<Class> at a.rb:9" => -> { t::Nominal.new(t::AnonymousClassName.build("Class", "a.rb:9:1")) },
      "#<Module> at a.rb:1" => -> { t::Nominal.new(t::AnonymousClassName.build("Module", "a.rb:1:1")) },
      "singleton(Integer)" => -> { t::Singleton.new("Integer") },
      "singleton(String)" => -> { t::Singleton.new("String") },
      "singleton(#<Class> at a.rb:1)" => -> { t::Singleton.new(t::AnonymousClassName.build("Class", "a.rb:1:1")) },
      "singleton(#<Class> at a.rb:9)" => -> { t::Singleton.new(t::AnonymousClassName.build("Class", "a.rb:9:1")) },
      "int<1, 2>" => -> { t::IntegerRange.new(1, 2) },
      "int<1, 3>" => -> { t::IntegerRange.new(1, 3) },
      "int<1, max>" => -> { t::IntegerRange.new(1, t::IntegerRange::POS_INFINITY) },
      "int<min, 2>" => -> { t::IntegerRange.new(t::IntegerRange::NEG_INFINITY, 2) },
      "float<0.0, 1.0>" => -> { t::FloatRange.new(0.0, 1.0) },
      "float<0.0, 1.0)" => -> { t::FloatRange.new(0.0, 1.0, exclude_end: true) },
      "float<0.0, 2.0>" => -> { t::FloatRange.new(0.0, 2.0) },
      "float<-1.0, 1.0>" => -> { t::FloatRange.new(-1.0, 1.0) },
      "[Integer]" => -> { t::Tuple.new([int.call]) },
      "[Integer, String]" => -> { t::Tuple.new([int.call, str.call]) },
      "[String, Integer]" => -> { t::Tuple.new([str.call, int.call]) },
      "[[Integer]]" => -> { t::Tuple.new([t::Tuple.new([int.call])]) },
      "[]" => -> { t::Tuple.new([]) },
      "{}" => -> { t::HashShape.new({}) },
      "{a: Integer}" => -> { t::HashShape.new({ a: int.call }) },
      "{a: String}" => -> { t::HashShape.new({ a: str.call }) },
      '{"a" => Integer}' => -> { t::HashShape.new({ "a" => int.call }) },
      "{a: Integer, b: String}" => -> { t::HashShape.new({ a: int.call, b: str.call }) },
      "{b: String, a: Integer}" => -> { t::HashShape.new({ b: str.call, a: int.call }) }, # x.keys.first
      "{?a: Integer}" => -> { t::HashShape.new({ a: int.call }, optional_keys: [:a]) },
      "{a: Integer, ...}" => -> { t::HashShape.new({ a: int.call }, extra_keys: :open) },
      "{readonly a: Integer}" => -> { t::HashShape.new({ a: int.call }, read_only_keys: [:a]) },
      "Data.define(:x)" => -> { t::DataClass.new([:x]) },
      "Data.define(:y)" => -> { t::DataClass.new([:y]) },
      "Data.define(:x, :y)" => -> { t::DataClass.new(%i[x y]) },
      "Data.define(:y, :x)" => -> { t::DataClass.new(%i[y x]) },
      "Data.define(:x) named P" => -> { t::DataClass.new([:x], "P") },
      "Data.define(:x) named Q" => -> { t::DataClass.new([:x], "Q") },
      "Data(x: Integer)" => -> { t::DataInstance.new({ x: int.call }) },
      "Data(x: String)" => -> { t::DataInstance.new({ x: str.call }) },
      "P(x: Integer)" => -> { t::DataInstance.new({ x: int.call }, "P") },
      # The issue's first fixture: `describe` drops `keyword_init`.
      "Struct.new(:x)" => -> { t::StructClass.new([:x]) },
      "Struct.new(:x, keyword_init: true)" => -> { t::StructClass.new([:x], keyword_init: true) },
      "Struct.new(:y)" => -> { t::StructClass.new([:y]) },
      "Struct.new(:x) named P" => -> { t::StructClass.new([:x], "P") },
      "Struct.new(:x, keyword_init: true) named P" => -> { t::StructClass.new([:x], "P", keyword_init: true) },
      "Struct(x: Integer)" => -> { t::StructInstance.new({ x: int.call }) },
      "Struct(x: String)" => -> { t::StructInstance.new({ x: str.call }) },
      "P struct (x: Integer)" => -> { t::StructInstance.new({ x: int.call }, "P") },
      "Integer | String" => -> { t::Union.new([int.call, str.call]) },
      "String | Integer" => -> { t::Union.new([str.call, int.call]) },
      "Integer | String | 1" => -> { t::Union.new([int.call, str.call, one.call]) },
      "Integer - 1" => -> { t::Difference.new(int.call, one.call) },
      "String - 1" => -> { t::Difference.new(str.call, one.call) },
      "Integer - Integer" => -> { t::Difference.new(int.call, int.call) },
      "String & lowercase?" => -> { t::Refined.new(str.call, :lowercase) },
      "String & uppercase?" => -> { t::Refined.new(str.call, :uppercase) },
      "Integer & lowercase?" => -> { t::Refined.new(int.call, :lowercase) },
      "Integer & String" => -> { t::Intersection.new([int.call, str.call]) },
      "String & Integer" => -> { t::Intersection.new([str.call, int.call]) },
      "_Each" => -> { t::Interface.new("_Each") },
      "_Each[Integer]" => -> { t::Interface.new("_Each", [int.call]) },
      "_ToS" => -> { t::Interface.new("_ToS") },
      # `App#describe` drops the bound.
      "a::f[Integer] bound top" => -> { t::App.new(:"a::f", [int.call], bound: t::Top.instance) },
      "a::f[Integer] bound Integer" => -> { t::App.new(:"a::f", [int.call], bound: int.call) },
      "a::f[String] bound top" => -> { t::App.new(:"a::f", [str.call], bound: t::Top.instance) },
      "a::g[Integer] bound top" => -> { t::App.new(:"a::g", [int.call], bound: t::Top.instance) },
      "Result[Integer, String]" => -> { t::Result.new(int.call, str.call) },
      "Result[String, Integer]" => -> { t::Result.new(str.call, int.call) },
      "Maybe[Integer]" => -> { t::Maybe.new(int.call) },
      "Maybe[String]" => -> { t::Maybe.new(str.call) },
      "Integer#to_s" => -> { t::BoundMethod.new(receiver_type: int.call, method_name: :to_s) },
      "Integer#abs" => -> { t::BoundMethod.new(receiver_type: int.call, method_name: :abs) },
      "String#to_s" => -> { t::BoundMethod.new(receiver_type: str.call, method_name: :to_s) }
    }

    leaves = carriers.merge(scalars.to_h { |label, value| ["Constant #{label}", -> { t::Constant.new(value.call) }] })

    # Every leaf inside each kind of container, so a difference is seen at depth and not only at the root, and two
    # containers holding one leaf stay apart.
    wrappers = {
      "[%s]" => ->(inner) { t::Tuple.new([inner]) },
      "{k: %s}" => ->(inner) { t::HashShape.new({ k: inner }) },
      "Array[%s]" => ->(inner) { t::Nominal.new("Array", [inner]) },
      "%s | nil" => ->(inner) { t::Union.new([inner, t::Constant.new(nil)]) },
      "Dynamic[%s]" => ->(inner) { t::Dynamic.new(inner) },
      "Struct(x: %s)" => ->(inner) { t::StructInstance.new({ x: inner }) },
      "a::f[Integer] bound %s" => ->(inner) { t::App.new(:"a::f", [t::Nominal.new("Integer")], bound: inner) },
      "[[%s], %s]" => ->(inner) { t::Tuple.new([t::Tuple.new([inner]), inner]) }
    }

    nested = wrappers.flat_map do |pattern, wrap|
      leaves.map { |label, build| [pattern.gsub("%s") { label }, -> { wrap.call(build.call) }] }
    end.to_h

    # A wrapped leaf that is itself another recipe: the same type reached two ways, kept once.
    duplicates = ["[Integer]", "[[Integer]]", "Array[Integer]", "Array[String]", "Dynamic[Integer]", "Dynamic[top]",
                  "Struct(x: Integer)", "Struct(x: String)", "a::f[Integer] bound top", "a::f[Integer] bound Integer",
                  "{k: Integer}", "Dynamic[Constant 1]", "Integer | nil"]
    recipes = leaves.merge(nested.except(*duplicates))
    [scalars, recipes]
  end
end

# Issue #3536 (ADR-134 I11) — the ADR-89 WD2 gate stores `exact_digest(return type)` and skips a def's readers when
# the re-evaluated return has the same one. So two types may share a key only when they are the same type. The
# property below builds a set of types from recipes that are pairwise different by construction, twice over (so no
# two compared objects are the same object), and requires a shared key exactly where the recipe is shared.
RSpec.describe Rigor::Cache::ValueDigest, ".exact_digest" do
  def key(value)
    described_class.exact_digest(value)
  end

  let(:t) { Rigor::Type }
  let(:scalars) { ExactDigestTypeRecipes.scalars }
  let(:recipes) { ExactDigestTypeRecipes.recipes }

  # What the two guards below cover is the carrier classes under `Rigor::Type`, nested ones included. A carrier
  # defined outside that namespace is keyed the same way (its class name and instance variables) but is in neither.
  it "covers every carrier class under Rigor::Type and every class a Constant carries" do
    built = recipes.values.map { |build| build.call.class }.uniq

    expect(built).to match_array(ExactDigestTypeRecipes.carrier_classes)
    expect(t::Constant::SCALAR_CLASSES - [Date, Time]).to all(
      satisfy { |klass| scalars.values.any? { |value| value.call.instance_of?(klass) } }
    )
    expect(scalars.values.map(&:call)).to include(an_instance_of(Date), an_instance_of(DateTime), an_instance_of(Time))
  end

  it "finds a carrier class nested below Rigor::Type" do
    stub_const("Rigor::Type::Deep", Module.new)
    stub_const("Rigor::Type::Deep::Nested", Class.new { def describe(_verbosity = :short) = "nested" })

    expect(ExactDigestTypeRecipes.carrier_classes).to include(Rigor::Type::Deep::Nested)
  end

  # The key of an object that defines `marshal_dump` or `_dump` is the key of what that returns, so a carrier
  # whose hook left a field out would share a key across values of that field. No carrier defines one.
  def carriers_with_a_dump_hook
    ExactDigestTypeRecipes.carrier_classes.select do |klass|
      %i[marshal_dump _dump].any? { |hook| klass.method_defined?(hook) || klass.private_method_defined?(hook) }
    end
  end

  it "finds no carrier class under Rigor::Type that defines marshal_dump or _dump" do
    expect(carriers_with_a_dump_hook).to eq([])
  end

  it "would find one that did, a private hook included, and such a hook does fold two values" do
    hooked = Class.new do
      def initialize(kept, dropped)
        @kept = kept
        @dropped = dropped
      end

      def describe(_verbosity = :short) = "hooked"

      private

      def marshal_dump = [@kept]
    end
    stub_const("Rigor::Type::Hooked", hooked)

    expect(carriers_with_a_dump_hook).to eq([hooked])
    expect(key(hooked.new(1, :a))).to eq(key(hooked.new(1, :b)))
  end

  it "gives two of #{ExactDigestTypeRecipes.recipes.size} generated types one key exactly when they are one type" do
    left = recipes.transform_values { |build| key(build.call) }
    right = recipes.transform_values { |build| key(build.call) }

    expect(left.values).to all(be_a(String).and(have_attributes(bytesize: 32)))
    # The same recipe built twice shares a key ...
    expect(recipes.keys.reject { |label| left[label] == right[label] }).to eq([])
    # ... and no two recipes do.
    shared = left.keys.group_by { |label| left[label] }.values.select { |labels| labels.size > 1 }
    expect(shared).to eq([])
  end

  it "never gives one key to two types `==` tells apart" do
    types = recipes.transform_values(&:call)
    keys = types.transform_values { |type| key(type) }
    coarser = types.keys.combination(2).select { |a, b| keys[a] == keys[b] && types[a] != types[b] }

    expect(coarser).to eq([])
  end

  # Where `==` on the carriers is the coarser relation. Each pair is one `==` folds and a Ruby program tells apart,
  # so the key keeps them apart; the gate then re-checks a reader `==` would have skipped.
  {
    '"a" and "a".b' => ['Constant "a"', 'Constant "a".b'],
    "1..2 and 1.0..2.0" => ["Constant 1..2", "Constant 1.0..2.0"],
    "Complex(1, 0) and Complex(1.0, 0)" => ["Constant Complex(1, 0)", "Constant Complex(1.0, 0)"],
    "/a/ and /a/n" => ["Constant /a/", "Constant /a/n"],
    'Set["a"] and Set["a".b]' => ['Constant Set["a"]', 'Constant Set["a".b]'],
    "Set[1, 2] and Set[2, 1]" => ["Constant Set[1, 2]", "Constant Set[2, 1]"],
    "one instant in two zones" => ["Constant Time 2020-01-01 UTC", "Constant Time 2020-01-01 +09:00, the same instant"],
    "a Hash shape's key order" => ["{a: Integer, b: String}", "{b: String, a: Integer}"],
    "a Float range's end spelling" => ["[float<0.0, 1.0>]", "[float<0.0, 1.0>]"]
  }.each do |desc, (first, second)|
    it "keeps #{desc} apart, which `==` folds" do
      a = recipes.fetch(first).call
      b = recipes.fetch(second).call
      b = t::Tuple.new([t::FloatRange.new(0.0, 1.0.next_float, exclude_end: true)]) if first == second

      expect(a).to eq(b)
      expect(key(a)).not_to eq(key(b))
    end
  end

  it "keys a type alike before and after the Marshal round trip a snapshot's call keys take" do
    moved = recipes.reject { |_label, build| key(Marshal.load(Marshal.dump(build.call))) == key(build.call) }

    expect(moved.keys).to eq([])
  end

  it "reads no identity or frozenness: a type holding one String twice keys as one holding two copies" do
    shared = "x".b
    one_object = t::Tuple.new([t::Constant.new(shared), t::Constant.new(shared)])
    two_objects = t::Tuple.new([t::Constant.new("x".b), t::Constant.new(+"x".b)])

    expect(key(one_object)).to eq(key(two_objects))
  end

  it "raises for a type holding state it cannot read, which the gate takes as a moved return" do
    opaque = Struct.new(:callback).new(-> {})

    expect { key(t::Tuple.new([opaque])) }.to raise_error(described_class::Uncanonicalisable)
  end

  it "leaves `hexdigest` folding an ASCII-only String's encoding, as `==` has it" do
    expect(described_class.hexdigest("a")).to eq(described_class.hexdigest("a".b))
    expect(key("a")).not_to eq(key("a".b))
  end
end
